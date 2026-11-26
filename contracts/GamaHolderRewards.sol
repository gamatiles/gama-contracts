// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";

interface IGamaLaunchpadRewards {
    function rewardsPublisher() external view returns (address);
    function tokenCreatorBalance(address recipient, address token) external view returns (uint256);
    function claimCreatorFees(address[] calldata tokens, address to) external returns (uint256);
}

/// @title GamaHolderRewards
/// @notice Pays a token's creator fees to its holders, split by how much each held and for how long.
///
/// One clone per token, deployed by the launchpad at launch and set as the token's permanent creator fee wallet,
/// so every creator fee the token earns accrues here. The split is worked out off-chain from the chain's own
/// transfers: for each round (an "epoch"), a holder's weight is their balance multiplied by the seconds they held
/// it during the round, and the round's pot is shared in proportion to those weights. The launchpad's rewards
/// publisher posts each round as a Merkle root over (epoch, holder, amount) and the amounts are then paid out;
/// anyone may submit a payout, and it always goes to the holder it was allocated to.
///
/// A round's unpaid amounts stay reserved for CLAIM_WINDOW, after which anyone may roll them back into the pot
/// for the next round. A round can never pay out more than its own total, so no round can touch what another round
/// reserved. The publisher can only allocate what this contract holds, and never to itself in a way the
/// published list would not show: every round's full list is public (see `EpochPublished.uri`).
contract GamaHolderRewards {
    struct Epoch {
        bytes32 root;
        uint128 total;
        uint128 claimed;
        uint64 publishedAt;
        uint64 expiresAt;
        bool rolledOver;
    }

    uint256 public constant CLAIM_WINDOW = 90 days;
    /// @notice Shortest time between two rounds. A round sent twice (a transaction thought lost that lands after its
    /// replacement, or two publishers running at once) is refused instead of paying the same period twice.
    /// Rounds are posted every 10 minutes; half of that leaves room for a late block and still stops a duplicate.
    uint256 public constant MIN_ROUND_GAP = 5 minutes;

    address public launchpad;
    address public token;
    /// @notice ETH reserved for published rounds and not yet paid out.
    uint256 public allocated;
    uint256 public totalDistributed;

    Epoch[] private _epochs;
    mapping(uint256 => mapping(address => bool)) public hasClaimed;

    uint256 private _lock = 1;

    event Harvested(uint256 amount);
    event EpochPublished(uint256 indexed epoch, bytes32 root, uint256 total, uint64 expiresAt, string uri);
    event Claimed(uint256 indexed epoch, address indexed account, uint256 amount);
    event ClaimFailed(uint256 indexed epoch, address indexed account, uint256 amount);
    event RolledOver(uint256 indexed epoch, uint256 amount);

    error AlreadyInitialized();
    error NotPublisher();
    error NotLaunchpad();
    error OverAllocated();
    error TooSoon();
    error UnknownEpoch();
    error EpochClosed();
    error EpochOpen();
    error AlreadyClaimed();
    error InvalidProof();
    error Reentrant();

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrant();
        _lock = 2;
        _;
        _lock = 1;
    }

    /// @dev Called once by the launchpad right after cloning.
    function initialize(address token_) external {
        if (launchpad != address(0)) revert AlreadyInitialized();
        launchpad = msg.sender;
        token = token_;
        _lock = 1;
    }

    /// @dev Only the launchpad pays in (creator fee claims). Anything else is refused so it can't skew the pot.
    receive() external payable {
        if (msg.sender != launchpad) revert NotLaunchpad();
    }

    // ------------------------------------------------------------------ views

    function epochCount() external view returns (uint256) {
        return _epochs.length;
    }

    function getEpoch(uint256 id) external view returns (Epoch memory) {
        if (id >= _epochs.length) revert UnknownEpoch();
        return _epochs[id];
    }

    /// @notice ETH here that no round has claimed yet.
    function unallocated() public view returns (uint256) {
        return address(this).balance - allocated;
    }

    /// @notice What the next round can share out: the unallocated balance plus fees still waiting in the launchpad.
    function pot() external view returns (uint256) {
        return unallocated() + IGamaLaunchpadRewards(launchpad).tokenCreatorBalance(address(this), token);
    }

    /// @notice The leaf a holder's allocation in a round is proven against (OpenZeppelin StandardMerkleTree format).
    function leaf(uint256 id, address account, uint256 amount) public pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(id, account, amount))));
    }

    // ---------------------------------------------------------------- rounds

    /// @notice Pull this token's accrued creator fees out of the launchpad. Anyone may call it.
    function harvest() public returns (uint256 amount) {
        IGamaLaunchpadRewards lp = IGamaLaunchpadRewards(launchpad);
        if (lp.tokenCreatorBalance(address(this), token) == 0) return 0;
        address[] memory tokens = new address[](1);
        tokens[0] = token;
        amount = lp.claimCreatorFees(tokens, address(this));
        emit Harvested(amount);
    }

    /// @notice Post a round: `root` commits to every (epoch, holder, amount); `total` is their sum. Publisher only.
    function publish(bytes32 root, uint256 total, string calldata uri) external nonReentrant returns (uint256 id) {
        if (msg.sender != IGamaLaunchpadRewards(launchpad).rewardsPublisher()) revert NotPublisher();
        id = _epochs.length;
        if (id > 0 && block.timestamp < uint256(_epochs[id - 1].publishedAt) + MIN_ROUND_GAP) revert TooSoon();
        harvest();
        if (total > unallocated() || total > type(uint128).max) revert OverAllocated();
        uint64 expiresAt = uint64(block.timestamp + CLAIM_WINDOW);
        _epochs.push(Epoch({root: root, total: uint128(total), claimed: 0, publishedAt: uint64(block.timestamp), expiresAt: expiresAt, rolledOver: false}));
        allocated += total;
        emit EpochPublished(id, root, total, expiresAt, uri);
    }

    /// @notice Pay `account` its allocation in round `id`. Anyone may submit it; the ETH always goes to `account`.
    function claim(uint256 id, address account, uint256 amount, bytes32[] calldata proof) external nonReentrant {
        if (id >= _epochs.length) revert UnknownEpoch();
        Epoch storage e = _epochs[id];
        if (e.rolledOver || block.timestamp > e.expiresAt) revert EpochClosed();
        if (hasClaimed[id][account]) revert AlreadyClaimed();
        if (!_claim(id, account, amount, proof)) revert InvalidProof();
    }

    struct Payout {
        uint256 epoch;
        address account;
        uint256 amount;
        bytes32[] proof;
    }

    /// @notice Pay many allocations at once. One that can't be paid (bad proof, already paid, or a wallet that
    /// refuses ETH) is skipped instead of failing the batch.
    function claimMany(Payout[] calldata payouts) external nonReentrant returns (uint256 paid) {
        for (uint256 i; i < payouts.length; i++) {
            Payout calldata p = payouts[i];
            if (_claim(p.epoch, p.account, p.amount, p.proof)) paid++;
        }
    }

    /// @notice Return a round's unpaid amount to the pot once its claim window has passed. Anyone may call it.
    function rollOver(uint256 id) external nonReentrant {
        if (id >= _epochs.length) revert UnknownEpoch();
        Epoch storage e = _epochs[id];
        if (e.rolledOver) revert EpochClosed();
        if (block.timestamp <= e.expiresAt) revert EpochOpen();
        e.rolledOver = true;
        uint256 rest = e.total - e.claimed;
        allocated -= rest;
        emit RolledOver(id, rest);
    }

    /// @dev Returns false (changing nothing) when the allocation can't be paid.
    function _claim(uint256 id, address account, uint256 amount, bytes32[] calldata proof) private returns (bool) {
        if (id >= _epochs.length) return false;
        Epoch storage e = _epochs[id];
        if (e.rolledOver || block.timestamp > e.expiresAt) return false;
        if (hasClaimed[id][account]) return false;
        // A round pays out at most what it reserved: a root whose leaves add up to more than `total` (a publisher's
        // mistake or a stolen publisher key) can't reach the ETH reserved for other rounds.
        if (amount > uint256(e.total) - uint256(e.claimed)) return false;
        if (!MerkleProof.verifyCalldata(proof, e.root, leaf(id, account, amount))) return false;

        hasClaimed[id][account] = true;
        e.claimed += uint128(amount);
        allocated -= amount;
        totalDistributed += amount;
        (bool ok,) = account.call{value: amount, gas: 30_000}("");
        if (!ok) {
            // A wallet that refuses ETH keeps its allocation; it rolls back into the pot when the round closes.
            hasClaimed[id][account] = false;
            e.claimed -= uint128(amount);
            allocated += amount;
            totalDistributed -= amount;
            emit ClaimFailed(id, account, amount);
            return false;
        }
        emit Claimed(id, account, amount);
        return true;
    }
}
