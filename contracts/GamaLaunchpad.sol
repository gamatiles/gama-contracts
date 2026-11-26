// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {GamaToken} from "./GamaToken.sol";

interface IGamaHolderRewards {
    function initialize(address token) external;
}

interface IUniswapV2Factory {
    function getPair(address a, address b) external view returns (address);
    function createPair(address a, address b) external returns (address);
}

interface IUniswapV2Pair {
    function mint(address to) external returns (uint256);
    function swap(uint256 amount0Out, uint256 amount1Out, address to, bytes calldata data) external;
    function getReserves() external view returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);
}

interface IWETH {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
    function transfer(address to, uint256 value) external returns (bool);
}

/// @title GamaLaunchpad
/// @notice Token launchpad for GIWA. Every token trades on a virtual constant-product bonding curve
/// (inner market) that holds the whole supply. When the curve is sold out it graduates: the ETH raised plus
/// the held-back supply seed a Uniswap V2 pool (outer market) at the curve's final price and the LP tokens
/// are burned. The pool only trades through this contract, so the same fee applies everywhere: a share of
/// every buy and sell, always taken in ETH and paid to the platform. Tokens carry no transfer tax.
///
/// Defaults: 1B supply, 1.68 ETH virtual reserve, graduation once 4.2 ETH is raised, 1% fee,
/// 0.0005 ETH launch fee. The fee rate is fixed per token at launch.
///
/// Creator fee: a creator can add their own fee of up to 10% of every trade, charged on top of
/// the platform fee, on the curve and in the pool, fixed at launch. Where it goes is also fixed at launch:
///   - Buyback & burn: `buybackBps` of it (0-100%) buys the token back in the same trade and sends it to 0x…dEaD.
///     On the curve the buyback never takes the last tokens (it never graduates a token); when it can't run, that
///     part goes on to the fee's destination instead.
///   - The rest accrues to the token's fee wallet, claimed with `claimCreatorFees`, or, with `toHolders`, to a
///     GamaHolderRewards clone deployed at launch, which pays it to the token's holders by balance and time held.
///     That choice is permanent: a holders token's fee wallet can never be changed.
/// Snipe protection: for the first 5 seconds after launch buys pay an extra tax that starts at 99% and decays to
/// zero (the creator, its fee wallet and up to 32 wallets named at launch are exempt). The tax goes to the
/// platform, never to the creator, so a creator gains nothing from baiting buyers into the first seconds.
///
/// Events: `Trade.fee` and `PoolTrade.fee` are the total fee of the trade (platform + creator + snipe tax), so
/// the trader paid `ethAmount + fee` on buys and received `ethAmount - fee` on sells. A buyback is not a trade: it
/// emits `BuybackBurned` (with the curve's new state when it ran on the curve).
contract GamaLaunchpad is Ownable2Step, ReentrancyGuard {
    struct Curve {
        address creator;
        uint256 virtualEth;
        uint256 virtualToken;
        uint256 realEth;
        uint256 realToken;
        bool graduated;
        uint256 feeBps;
    }

    /// @notice Per-token creator fee: who collects it, the rate, and when the token launched (snipe window).
    struct CreatorFee {
        address recipient;
        uint16 bps;
        uint40 launchedAt;
        /// Share of the creator fee (bps of it) spent on buyback & burn.
        uint16 buybackBps;
        /// The recipient is the token's GamaHolderRewards clone, for good.
        bool holders;
    }

    /// @notice Creator settings chosen at launch. A zero recipient means the creator's own wallet (ignored when
    /// `toHolders`). `buybackBps` is the share of the creator fee, in bps of it, that buys back and burns.
    struct LaunchParams {
        address creatorFeeRecipient;
        uint256 creatorFeeBps;
        address[] snipeExempt;
        uint256 buybackBps;
        bool toHolders;
    }

    struct Metadata {
        string imageURI;
        string description;
        string twitter;
        string telegram;
        string website;
    }

    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 public constant BPS = 10_000;
    uint256 public constant MAX_TRADE_FEE_BPS = 500;
    /// @notice Hard ceiling for any creator fee; the owner's `maxCreatorFeeBps` can only be set at or below it.
    uint256 public constant CREATOR_FEE_CAP_BPS = 1_000;
    uint256 public constant SNIPE_WINDOW = 5;
    uint256 public constant MAX_SNIPE_EXEMPT = 32;
    /// @notice Hard ceiling for the launch fee, so the owner can't price everyone out of launching.
    uint256 public constant MAX_CREATION_FEE = 0.01 ether;

    address public immutable v2Factory;
    /// @notice Kept for interface compatibility; trades of tokens from this launchpad never use it.
    address public immutable v2Router;
    address public immutable weth;
    bytes32 public immutable pairInitCodeHash;
    /// @notice The GamaHolderRewards implementation every holders token gets a clone of.
    address public immutable rewardsImplementation;

    /// @notice Receives every fee: the launch fee and the trade fee on the curve and in the pool.
    address public feeRecipient;
    uint256 public tradeFeeBps = 100;
    uint256 public creationFee = 0.0005 ether;

    // 1.68 ETH virtual + 4.2 ETH raised: the curve sells 35/49 of its virtual token reserve and the pool
    // gets 10/49 at the final price, so curve + pool = 45/49 of it = the supply.
    uint256 public totalSupply_ = 1_000_000_000 ether;
    uint256 public curveSupply = 777_777_778 ether;
    uint256 public initialVirtualToken = 1_088_888_889 ether;
    uint256 public initialVirtualEth;

    mapping(address => Curve) public curves;
    address[] public allTokens;

    /// @notice Highest creator fee a new launch may set.
    uint256 public maxCreatorFeeBps = 1_000;
    mapping(address => CreatorFee) public creatorFees;
    mapping(address => mapping(address => bool)) public snipeExempt;
    /// @notice Creator fees waiting to be claimed, per fee wallet (across all its tokens).
    mapping(address => uint256) public creatorBalance;
    /// @notice The same per fee wallet and token, which is what a claim picks from.
    mapping(address => mapping(address => uint256)) public tokenCreatorBalance;
    uint256 public totalCreatorBalance;
    /// @notice Who posts holder-reward rounds to every token's GamaHolderRewards (read live by the clones).
    address public rewardsPublisher;
    /// @notice Tokens sent to 0x…dEaD by buybacks, per token.
    mapping(address => uint256) public buybackBurned;

    event TokenCreated(
        address indexed token,
        address indexed creator,
        string name,
        string symbol,
        Metadata meta,
        address pair,
        uint256 virtualEth,
        uint256 virtualToken,
        uint256 curveSupply
    );
    event Trade(
        address indexed token,
        address indexed trader,
        bool isBuy,
        uint256 ethAmount,
        uint256 tokenAmount,
        uint256 fee,
        uint256 virtualEth,
        uint256 virtualToken,
        uint256 realEth,
        uint256 realToken
    );
    /// @notice A trade in the graduated pool. `ethAmount` is what reached or left the pool (fee excluded on
    /// buys, included on sells, as for curve trades); the pool's own Swap event carries the same amounts.
    event PoolTrade(address indexed token, address indexed trader, bool isBuy, uint256 ethAmount, uint256 tokenAmount, uint256 fee);
    event Graduated(address indexed token, address indexed pair, uint256 ethToLp, uint256 tokensToLp, uint256 tokensBurned, uint256 fee);
    event CreatorFeeConfigured(address indexed token, address indexed recipient, uint256 bps);
    event CreatorFeeAccrued(address indexed token, address indexed recipient, uint256 amount);
    event SnipeTaxCharged(address indexed token, address indexed trader, uint256 amount);
    event SnipeExempt(address indexed token, address indexed wallet);
    /// @notice Where a token's creator fee goes, set once at launch.
    event FeeDestinationConfigured(address indexed token, address indexed recipient, bool holders, uint256 buybackBps);
    /// @notice A buyback spent `ethIn` of creator fees on `tokensBurned` and sent them to 0x…dEaD. On the curve
    /// (`inPool` false) the four reserves are the curve's state after it, as in `Trade`.
    event BuybackBurned(
        address indexed token,
        uint256 ethIn,
        uint256 tokensBurned,
        bool inPool,
        uint256 virtualEth,
        uint256 virtualToken,
        uint256 realEth,
        uint256 realToken
    );
    event RewardsPublisherUpdated(address publisher);
    event CreatorFeeRecipientUpdated(address indexed token, address indexed previousRecipient, address indexed newRecipient);
    event CreatorFeesClaimed(address indexed recipient, address indexed to, uint256 amount);
    /// @notice One token's part of a claim, emitted before that claim's `CreatorFeesClaimed`.
    event CreatorFeeClaimed(address indexed token, address indexed recipient, address indexed to, uint256 amount);
    event MaxCreatorFeeUpdated(uint256 bps);
    event ParamsUpdated(uint256 totalSupply, uint256 curveSupply, uint256 initialVirtualToken, uint256 initialVirtualEth);
    event FeesUpdated(address feeRecipient, uint256 tradeFeeBps, uint256 creationFee);

    error UnknownToken();
    error AlreadyGraduated();
    error Slippage();
    error ZeroAmount();
    error InvalidParams();
    error InsufficientCreationFee();
    error TransferFailed();
    error CreatorFeeTooHigh();
    error TooManySnipeExempt();
    error NotCreatorFeeRecipient();
    error HoldersPermanent();

    constructor(
        address v2Factory_,
        address v2Router_,
        address weth_,
        bytes32 pairInitCodeHash_,
        address feeRecipient_,
        uint256 initialVirtualEth_,
        address rewardsImplementation_
    ) Ownable(msg.sender) {
        if (feeRecipient_ == address(0) || initialVirtualEth_ == 0 || rewardsImplementation_.code.length == 0) revert InvalidParams();
        rewardsImplementation = rewardsImplementation_;
        v2Factory = v2Factory_;
        v2Router = v2Router_;
        weth = weth_;
        pairInitCodeHash = pairInitCodeHash_;
        feeRecipient = feeRecipient_;
        initialVirtualEth = initialVirtualEth_;
    }

    /// @dev Only WETH unwrapping sends ETH here.
    receive() external payable {
        if (msg.sender != weth) revert TransferFailed();
    }

    // ---------------------------------------------------------------- create

    /// @notice Launch without a creator fee (the creator's wallet still holds the fee-wallet role).
    function createToken(string calldata name, string calldata symbol, Metadata calldata meta, uint256 minTokensOut)
        external
        payable
        nonReentrant
        returns (address token)
    {
        token = _create(name, symbol, meta, minTokensOut);
        _setCreatorFee(token, msg.sender, 0, 0, false);
        _devBuy(token, minTokensOut);
    }

    /// @notice Launch with a creator fee of up to `maxCreatorFeeBps`, its buyback & burn share, its destination (a fee
    /// wallet, by default the creator, or the token's holders), and wallets exempt from the snipe tax.
    function createTokenWithCreatorFee(
        string calldata name,
        string calldata symbol,
        Metadata calldata meta,
        LaunchParams calldata p,
        uint256 minTokensOut
    ) external payable nonReentrant returns (address token) {
        if (p.creatorFeeBps > maxCreatorFeeBps) revert CreatorFeeTooHigh();
        if (p.snipeExempt.length > MAX_SNIPE_EXEMPT) revert TooManySnipeExempt();
        // A buyback or holder payouts need a creator fee to spend.
        if (p.buybackBps > BPS || ((p.toHolders || p.buybackBps > 0) && p.creatorFeeBps == 0)) revert InvalidParams();
        token = _create(name, symbol, meta, minTokensOut);
        address recipient = p.creatorFeeRecipient == address(0) ? msg.sender : p.creatorFeeRecipient;
        if (p.toHolders) {
            recipient = Clones.clone(rewardsImplementation);
            IGamaHolderRewards(recipient).initialize(token);
        }
        _setCreatorFee(token, recipient, p.creatorFeeBps, p.buybackBps, p.toHolders);
        for (uint256 i; i < p.snipeExempt.length; i++) {
            snipeExempt[token][p.snipeExempt[i]] = true;
            emit SnipeExempt(token, p.snipeExempt[i]);
        }
        _devBuy(token, minTokensOut);
    }

    function _create(string calldata name, string calldata symbol, Metadata calldata meta, uint256)
        internal
        returns (address token)
    {
        if (msg.value < creationFee) revert InsufficientCreationFee();
        if (bytes(name).length == 0 || bytes(symbol).length == 0) revert InvalidParams();

        token = address(new GamaToken(name, symbol, totalSupply_, v2Factory, weth, pairInitCodeHash));
        curves[token] = Curve({
            creator: msg.sender,
            virtualEth: initialVirtualEth,
            virtualToken: initialVirtualToken,
            realEth: 0,
            realToken: curveSupply,
            graduated: false,
            feeBps: tradeFeeBps
        });
        allTokens.push(token);

        emit TokenCreated(token, msg.sender, name, symbol, meta, GamaToken(token).pair(), initialVirtualEth, initialVirtualToken, curveSupply);
    }

    function _setCreatorFee(address token, address recipient, uint256 bps, uint256 buybackBps, bool holders) internal {
        creatorFees[token] = CreatorFee({
            recipient: recipient,
            bps: uint16(bps),
            launchedAt: uint40(block.timestamp),
            buybackBps: uint16(buybackBps),
            holders: holders
        });
        emit CreatorFeeConfigured(token, recipient, bps);
        emit FeeDestinationConfigured(token, recipient, holders, buybackBps);
    }

    /// @dev Launch fee to the platform, the rest of msg.value is the creator's opening buy (never sniper-taxed).
    /// The fee is read once, before it is paid: paying it calls the fee recipient, and nothing that call does may
    /// change how much of msg.value counts as the opening buy.
    function _devBuy(address token, uint256 minTokensOut) internal {
        uint256 fee = creationFee;
        uint256 devBuy = msg.value - fee;
        if (fee > 0) _send(feeRecipient, fee);
        if (devBuy > 0) _buy(token, devBuy, minTokensOut);
    }

    // ----------------------------------------------------------------- trade

    /// @notice Buy with ETH, on the curve or, once graduated, in the pool.
    function buy(address token, uint256 minTokensOut) external payable nonReentrant returns (uint256) {
        if (msg.value == 0) revert ZeroAmount();
        if (_known(token).graduated) return _poolBuy(token, msg.value, minTokensOut);
        return _buy(token, msg.value, minTokensOut);
    }

    /// @notice Sell for ETH, on the curve or, once graduated, in the pool. No approval needed: GamaToken counts this contract as approved.
    function sell(address token, uint256 tokenAmount, uint256 minEthOut) external nonReentrant returns (uint256 ethOut) {
        if (tokenAmount == 0) revert ZeroAmount();
        Curve storage c = _known(token);
        if (c.graduated) return _poolSell(token, tokenAmount, minEthOut);

        uint256 grossEth = (c.virtualEth * tokenAmount) / (c.virtualToken + tokenAmount);
        if (grossEth > c.realEth) grossEth = c.realEth;
        uint256 fee = (grossEth * _totalBps(token, false)) / BPS;
        ethOut = grossEth - fee;
        if (ethOut < minEthOut) revert Slippage();

        c.virtualEth -= grossEth;
        c.virtualToken += tokenAmount;
        c.realEth -= grossEth;
        c.realToken += tokenAmount;

        if (!GamaToken(token).transferFrom(msg.sender, address(this), tokenAmount)) revert TransferFailed();
        emit Trade(token, msg.sender, false, grossEth, tokenAmount, fee, c.virtualEth, c.virtualToken, c.realEth, c.realToken);

        _payFees(token, fee, false);
        _send(msg.sender, ethOut);
    }

    function _buy(address token, uint256 value, uint256 minTokensOut) internal returns (uint256 tokensOut) {
        Curve storage c = curves[token];
        uint256 ethIn;
        uint256 fee;
        uint256 refund;
        (tokensOut, ethIn, fee, refund) = _quoteBuy(c, value, _totalBps(token, true));
        if (tokensOut == 0 || tokensOut < minTokensOut) revert Slippage();

        c.virtualEth += ethIn;
        c.virtualToken -= tokensOut;
        c.realEth += ethIn;
        c.realToken -= tokensOut;

        if (!GamaToken(token).transfer(msg.sender, tokensOut)) revert TransferFailed();
        emit Trade(token, msg.sender, true, ethIn, tokensOut, fee, c.virtualEth, c.virtualToken, c.realEth, c.realToken);

        _payFees(token, fee, true);
        // Graduate before any ETH goes back to the buyer: the refund (an external call) only ever sees a
        // finished pool, never a sold-out curve without one.
        if (c.realToken == 0) _graduate(token, c);
        if (refund > 0) _send(msg.sender, refund);
    }

    // ------------------------------------------------------------------ pool

    function _poolBuy(address token, uint256 value, uint256 minTokensOut) internal returns (uint256 tokensOut) {
        uint256 fee = (value * _totalBps(token, true)) / BPS;
        uint256 ethIn = value - fee;
        address pair = GamaToken(token).pair();
        (uint256 rToken, uint256 rEth, bool tokenIs0) = _reserves(token, pair);
        tokensOut = _amountOut(ethIn, rEth, rToken);
        if (tokensOut == 0 || tokensOut < minTokensOut) revert Slippage();

        IWETH(weth).deposit{value: ethIn}();
        if (!IWETH(weth).transfer(pair, ethIn)) revert TransferFailed();
        IUniswapV2Pair(pair).swap(tokenIs0 ? tokensOut : 0, tokenIs0 ? 0 : tokensOut, address(this), "");
        if (!GamaToken(token).transfer(msg.sender, tokensOut)) revert TransferFailed();
        emit PoolTrade(token, msg.sender, true, ethIn, tokensOut, fee);

        _payFees(token, fee, true);
    }

    function _poolSell(address token, uint256 tokenAmount, uint256 minEthOut) internal returns (uint256 ethOut) {
        address pair = GamaToken(token).pair();
        (uint256 rToken, uint256 rEth, bool tokenIs0) = _reserves(token, pair);
        uint256 grossEth = _amountOut(tokenAmount, rToken, rEth);
        uint256 fee = (grossEth * _totalBps(token, false)) / BPS;
        ethOut = grossEth - fee;
        if (grossEth == 0 || ethOut < minEthOut) revert Slippage();

        // The pair only accepts tokens from this contract, so they pass through here.
        if (!GamaToken(token).transferFrom(msg.sender, address(this), tokenAmount)) revert TransferFailed();
        if (!GamaToken(token).transfer(pair, tokenAmount)) revert TransferFailed();
        IUniswapV2Pair(pair).swap(tokenIs0 ? 0 : grossEth, tokenIs0 ? grossEth : 0, address(this), "");
        IWETH(weth).withdraw(grossEth);
        emit PoolTrade(token, msg.sender, false, grossEth, tokenAmount, fee);

        _payFees(token, fee, false);
        _send(msg.sender, ethOut);
    }

    function _reserves(address token, address pair) internal view returns (uint256 rToken, uint256 rEth, bool tokenIs0) {
        (uint256 r0, uint256 r1,) = IUniswapV2Pair(pair).getReserves();
        tokenIs0 = token < weth;
        (rToken, rEth) = tokenIs0 ? (r0, r1) : (r1, r0);
    }

    /// @dev Uniswap V2's own formula (0.3% LP fee stays in the pool).
    function _amountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) internal pure returns (uint256) {
        if (amountIn == 0 || reserveIn == 0 || reserveOut == 0) return 0;
        uint256 inWithFee = amountIn * 997;
        return (inWithFee * reserveOut) / (reserveIn * 1000 + inWithFee);
    }

    // ------------------------------------------------------------ graduation

    function _graduate(address token, Curve storage c) internal {
        c.graduated = true;
        GamaToken(token).markGraduated();

        // No graduation fee: every wei raised on the curve goes into the pool. Tokens are matched to
        // the curve's final price; if the reserve can't cover that, all of it goes in (pool opens
        // slightly above the curve price). Any surplus tokens are burned.
        uint256 ethToLp = c.realEth;
        uint256 available = GamaToken(token).balanceOf(address(this));
        uint256 tokensToLp = (ethToLp * c.virtualToken) / c.virtualEth;
        if (tokensToLp > available) tokensToLp = available;
        uint256 burned = available - tokensToLp;
        c.realEth = 0;

        address pair = IUniswapV2Factory(v2Factory).getPair(token, weth);
        if (pair == address(0)) pair = IUniswapV2Factory(v2Factory).createPair(token, weth);

        IWETH(weth).deposit{value: ethToLp}();
        if (!IWETH(weth).transfer(pair, ethToLp)) revert TransferFailed();
        if (!GamaToken(token).transfer(pair, tokensToLp)) revert TransferFailed();
        if (burned > 0 && !GamaToken(token).transfer(DEAD, burned)) revert TransferFailed();
        IUniswapV2Pair(pair).mint(DEAD);

        emit Graduated(token, pair, ethToLp, tokensToLp, burned, 0);
    }

    // ----------------------------------------------------------------- views

    /// @notice Tokens out for `value` ETH (platform + creator fee included, no snipe tax), on the curve or in the pool.
    function quoteBuy(address token, uint256 value) external view returns (uint256 tokensOut, uint256 fee, uint256 refund) {
        return _quoteBuyAt(token, value, address(this));
    }

    /// @notice Like `quoteBuy`, for a given buyer: includes the snipe tax it would pay right now.
    function quoteBuyFor(address token, uint256 value, address trader)
        external
        view
        returns (uint256 tokensOut, uint256 fee, uint256 refund)
    {
        return _quoteBuyAt(token, value, trader);
    }

    function _quoteBuyAt(address token, uint256 value, address trader)
        internal
        view
        returns (uint256 tokensOut, uint256 fee, uint256 refund)
    {
        Curve storage c = _known(token);
        (uint256 platBps, uint256 creatorBps, uint256 snipeBps) = _feeBps(token, trader, trader != address(this));
        uint256 totalBps = platBps + creatorBps + snipeBps;
        if (c.graduated) {
            fee = (value * totalBps) / BPS;
            (uint256 rToken, uint256 rEth,) = _reserves(token, GamaToken(token).pair());
            return (_amountOut(value - fee, rEth, rToken), fee, 0);
        }
        (tokensOut,, fee, refund) = _quoteBuy(c, value, totalBps);
    }

    /// @notice ETH out (after the fee) for selling `tokenAmount`, on the curve or in the pool.
    function quoteSell(address token, uint256 tokenAmount) external view returns (uint256 ethOut, uint256 fee) {
        Curve storage c = _known(token);
        uint256 grossEth;
        if (c.graduated) {
            (uint256 rToken, uint256 rEth,) = _reserves(token, GamaToken(token).pair());
            grossEth = _amountOut(tokenAmount, rToken, rEth);
        } else {
            grossEth = (c.virtualEth * tokenAmount) / (c.virtualToken + tokenAmount);
            if (grossEth > c.realEth) grossEth = c.realEth;
        }
        fee = (grossEth * (c.feeBps + creatorFees[token].bps)) / BPS;
        ethOut = grossEth - fee;
    }

    /// @notice ETH (incl. fee) needed to buy out the remaining curve and graduate.
    function ethToGraduate(address token) external view returns (uint256) {
        Curve storage c = _known(token);
        if (c.graduated) return 0;
        uint256 feeBps = c.feeBps + creatorFees[token].bps;
        uint256 ethIn = _ceilDiv(c.virtualEth * c.realToken, c.virtualToken - c.realToken);
        return ethIn + _ceilDiv(ethIn * feeBps, BPS - feeBps);
    }

    /// @notice Snipe tax (bps of the buy) `trader` would pay on `token` right now.
    function snipeTaxBps(address token, address trader) external view returns (uint256 bps) {
        _known(token);
        (,, bps) = _feeBps(token, trader, true);
    }

    // ----------------------------------------------------------- creator fee

    /// @notice Pay out what the caller's fee wallet has accrued on `tokens`, to `to` (zero: the caller).
    function claimCreatorFees(address[] calldata tokens, address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0)) to = msg.sender;
        for (uint256 i; i < tokens.length; i++) {
            uint256 owed = tokenCreatorBalance[msg.sender][tokens[i]];
            if (owed == 0) continue;
            tokenCreatorBalance[msg.sender][tokens[i]] = 0;
            amount += owed;
            emit CreatorFeeClaimed(tokens[i], msg.sender, to, owed);
        }
        if (amount == 0) revert ZeroAmount();
        creatorBalance[msg.sender] -= amount;
        totalCreatorBalance -= amount;
        emit CreatorFeesClaimed(msg.sender, to, amount);
        _send(to, amount);
    }

    /// @notice Hand a token's fee-wallet role to another wallet. Moves future fees only; what was already
    /// accrued stays claimable by the old wallet.
    function transferCreatorFeeRecipient(address token, address newRecipient) external {
        CreatorFee storage cf = creatorFees[token];
        if (cf.recipient == address(0) || msg.sender != cf.recipient) revert NotCreatorFeeRecipient();
        if (cf.holders) revert HoldersPermanent();
        if (newRecipient == address(0)) revert InvalidParams();
        emit CreatorFeeRecipientUpdated(token, cf.recipient, newRecipient);
        cf.recipient = newRecipient;
    }

    function tokenCount() external view returns (uint256) {
        return allTokens.length;
    }

    // ----------------------------------------------------------------- admin

    /// @dev The setters below are nonReentrant like the trades: no call made from inside a launch, a trade or a claim
    /// (a fee payment, a refund) can change the settings that launch, trade or claim is running on.
    function setParams(uint256 supply, uint256 curveSupply_, uint256 virtualToken, uint256 virtualEth) external onlyOwner nonReentrant {
        if (curveSupply_ == 0 || curveSupply_ >= supply || virtualToken <= curveSupply_ || virtualEth == 0) {
            revert InvalidParams();
        }
        // At graduation the pool needs (virtualToken - curveSupply) * curveSupply / virtualToken tokens to open at
        // the curve's final price. With fewer held back the pool would open above it (free money for the first
        // seller); more is fine (the surplus is burned). 0.01% of slack absorbs rounding in whole-token params.
        uint256 poolNeeds = ((virtualToken - curveSupply_) * curveSupply_) / virtualToken;
        if ((supply - curveSupply_) * BPS < poolNeeds * (BPS - 1)) revert InvalidParams();
        // The pool a sold-out curve opens must be one Uniswap V2 can mint: reserves within uint112 and more than its
        // 1000 units of minimum liquidity (floor(sqrt(eth * tokens)) >= 1001, i.e. eth * tokens >= 1,002,001). Otherwise
        // the last buy could never go through.
        uint256 ethRaised = (virtualEth * curveSupply_) / (virtualToken - curveSupply_);
        if (supply > type(uint112).max || ethRaised > type(uint112).max || ethRaised * poolNeeds < 1_002_001) revert InvalidParams();
        totalSupply_ = supply;
        curveSupply = curveSupply_;
        initialVirtualToken = virtualToken;
        initialVirtualEth = virtualEth;
        emit ParamsUpdated(supply, curveSupply_, virtualToken, virtualEth);
    }

    /// @notice Cap for creator fees on future launches (never above CREATOR_FEE_CAP_BPS). Live tokens keep theirs.
    function setMaxCreatorFeeBps(uint256 bps) external onlyOwner nonReentrant {
        if (bps > CREATOR_FEE_CAP_BPS) revert InvalidParams();
        maxCreatorFeeBps = bps;
        emit MaxCreatorFeeUpdated(bps);
    }

    /// @notice Who may post holder-reward rounds. Changing it applies to every token's GamaHolderRewards at once.
    function setRewardsPublisher(address publisher) external onlyOwner nonReentrant {
        if (publisher == address(0)) revert InvalidParams();
        rewardsPublisher = publisher;
        emit RewardsPublisherUpdated(publisher);
    }

    /// @param tradeBps Fee for tokens created after this call (existing tokens keep theirs).
    function setFees(address recipient, uint256 tradeBps, uint256 creationFee_) external onlyOwner nonReentrant {
        if (recipient == address(0) || tradeBps > MAX_TRADE_FEE_BPS || creationFee_ > MAX_CREATION_FEE) revert InvalidParams();
        feeRecipient = recipient;
        tradeFeeBps = tradeBps;
        creationFee = creationFee_;
        emit FeesUpdated(recipient, tradeBps, creationFee_);
    }

    // -------------------------------------------------------------- internal

    /// @param feeBps Total fee of this buy (platform + creator + snipe tax), always below BPS.
    function _quoteBuy(Curve storage c, uint256 value, uint256 feeBps)
        internal
        view
        returns (uint256 tokensOut, uint256 ethIn, uint256 fee, uint256 refund)
    {
        fee = (value * feeBps) / BPS;
        ethIn = value - fee;
        tokensOut = (c.virtualToken * ethIn) / (c.virtualEth + ethIn);
        if (tokensOut >= c.realToken) {
            tokensOut = c.realToken;
            ethIn = _ceilDiv(c.virtualEth * tokensOut, c.virtualToken - tokensOut);
            fee = (ethIn * feeBps) / (BPS - feeBps);
            if (ethIn + fee > value) fee = value - ethIn;
            refund = value - ethIn - fee;
        }
    }

    /// @dev Fee rates of a trade: the token's platform fee, its creator fee and, for buys inside the snipe
    /// window by a non-exempt wallet, the snipe tax (capped so the buyer always keeps at least 1% of the spend).
    function _feeBps(address token, address trader, bool isBuy)
        internal
        view
        returns (uint256 platBps, uint256 creatorBps, uint256 snipeBps)
    {
        CreatorFee storage cf = creatorFees[token];
        platBps = curves[token].feeBps;
        creatorBps = cf.bps;
        if (!isBuy) return (platBps, creatorBps, 0);
        uint256 elapsed = block.timestamp - cf.launchedAt;
        if (elapsed >= SNIPE_WINDOW || trader == curves[token].creator || trader == cf.recipient || snipeExempt[token][trader]) {
            return (platBps, creatorBps, 0);
        }
        // ~99% at launch, decaying roughly 4x per second: 25% after 1s, 3% after 2s, zero from 5s.
        snipeBps = elapsed == 0 ? 9_900 : elapsed == 1 ? 2_500 : elapsed == 2 ? 300 : elapsed == 3 ? 40 : 5;
        uint256 room = BPS - 100 - platBps - creatorBps;
        if (snipeBps > room) snipeBps = room;
    }

    /// @dev Total fee rate of the caller's trade.
    function _totalBps(address token, bool isBuy) internal view returns (uint256) {
        (uint256 platBps, uint256 creatorBps, uint256 snipeBps) = _feeBps(token, msg.sender, isBuy);
        return platBps + creatorBps + snipeBps;
    }

    /// @dev Splits a trade's total fee. The creator's share is its fee rate only (the snipe tax goes to the platform
    /// with the platform fee). Of the creator's share, `buybackBps` buys back and burns; the rest accrues to the
    /// token's fee wallet (or holder rewards). Rates are read again here; they depend only on the token, the caller
    /// and the time, not on the trade.
    function _payFees(address token, uint256 fee, bool isBuy) internal {
        if (fee == 0) return;
        (uint256 platBps, uint256 creatorBps, uint256 snipeBps) = _feeBps(token, msg.sender, isBuy);
        uint256 total = platBps + creatorBps + snipeBps;
        uint256 snipe = (fee * snipeBps) / total;
        uint256 creatorShare = (fee * creatorBps) / total;
        if (snipe > 0) emit SnipeTaxCharged(token, msg.sender, snipe);
        if (fee > creatorShare) _send(feeRecipient, fee - creatorShare);
        if (creatorShare == 0) return;

        CreatorFee storage cf = creatorFees[token];
        uint256 burnEth = (creatorShare * cf.buybackBps) / BPS;
        if (burnEth > 0 && _buyback(token, burnEth)) creatorShare -= burnEth;
        if (creatorShare > 0) {
            address r = cf.recipient;
            creatorBalance[r] += creatorShare;
            tokenCreatorBalance[r][token] += creatorShare;
            totalCreatorBalance += creatorShare;
            emit CreatorFeeAccrued(token, r, creatorShare);
        }
    }

    /// @dev Spends `eth` buying `token` back, on its curve or in its pool, and sends what it buys to 0x…dEaD.
    /// Returns false, having changed nothing, when it can't run: too small to buy a token, or on the curve when it
    /// would take the last tokens (graduation is left to real buyers).
    function _buyback(address token, uint256 eth) internal returns (bool) {
        Curve storage c = curves[token];
        uint256 tokensOut;
        if (!c.graduated) {
            tokensOut = (c.virtualToken * eth) / (c.virtualEth + eth);
            if (tokensOut == 0 || tokensOut >= c.realToken) return false;
            c.virtualEth += eth;
            c.virtualToken -= tokensOut;
            c.realEth += eth;
            c.realToken -= tokensOut;
        } else {
            address pair = GamaToken(token).pair();
            (uint256 rToken, uint256 rEth, bool tokenIs0) = _reserves(token, pair);
            tokensOut = _amountOut(eth, rEth, rToken);
            if (tokensOut == 0) return false;
            IWETH(weth).deposit{value: eth}();
            if (!IWETH(weth).transfer(pair, eth)) revert TransferFailed();
            IUniswapV2Pair(pair).swap(tokenIs0 ? tokensOut : 0, tokenIs0 ? 0 : tokensOut, address(this), "");
        }
        if (!GamaToken(token).transfer(DEAD, tokensOut)) revert TransferFailed();
        buybackBurned[token] += tokensOut;
        emit BuybackBurned(token, eth, tokensOut, c.graduated, c.virtualEth, c.virtualToken, c.realEth, c.realToken);
        return true;
    }

    function _known(address token) internal view returns (Curve storage c) {
        c = curves[token];
        if (c.creator == address(0)) revert UnknownToken();
    }

    function _send(address to, uint256 amount) internal {
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    function _ceilDiv(uint256 a, uint256 b) internal pure returns (uint256) {
        return a == 0 ? 0 : (a - 1) / b + 1;
    }
}
