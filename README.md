# Gama Contracts

Solidity contracts behind [Gama](https://gamatiles.com), a token launchpad on GIWA.

Each token launches on a bonding curve and trades through the launchpad. When the curve sells out, the token graduates: the ETH raised and the held-back supply seed a Uniswap V2 pool at the curve's final price, and the LP tokens are burned. The pool only trades through the launchpad, so every trade pays its fee in ETH and tokens never carry a transfer tax.

## Contracts

| Contract | Role |
| --- | --- |
| [`GamaLaunchpad`](contracts/GamaLaunchpad.sol) | Launches tokens, runs the bonding curve, graduates tokens to Uniswap V2 and routes every buy and sell. Also handles creator fees (up to 10%), buyback & burn, and the 5-second snipe tax. |
| [`GamaToken`](contracts/GamaToken.sol) | The fixed-supply ERC-20 deployed for every launch. No transfer tax; its Uniswap V2 pair only trades with the launchpad. |
| [`GamaHolderRewards`](contracts/GamaHolderRewards.sol) | Optional per-token clone that pays the creator fee out to holders, weighted by balance × time held, in Merkle-root rounds. |

## Deployments

**GIWA Sepolia** (testnet, chain id 91342)

| Contract | Address |
| --- | --- |
| GamaLaunchpad | [`0x7abbC4bB4Fb7aa2cEA082697E87B828A691141CB`](https://sepolia-explorer.giwa.io/address/0x7abbC4bB4Fb7aa2cEA082697E87B828A691141CB) |
| GamaHolderRewards (implementation) | [`0x9b8FB612eE1ca8D406fADa71566573FC1149d5d7`](https://sepolia-explorer.giwa.io/address/0x9b8FB612eE1ca8D406fADa71566573FC1149d5d7) |

The launchpad deploys a `GamaToken` for every launch, and a `GamaHolderRewards` clone for every launch that sends its creator fee to holders.

**GIWA Mainnet**: not deployed yet.

## Build

- Solidity 0.8.28, optimizer enabled (200 runs), EVM version `cancun`
- OpenZeppelin Contracts 5.6.1

```sh
npm install
npx hardhat compile
```

These are the sources of the contracts deployed above. A few comment lines were reworded before publishing, so for `GamaLaunchpad` and `GamaToken` the compiled bytecode matches the deployed bytecode everywhere except the metadata hash (which also covers comments). `GamaHolderRewards` matches exactly, metadata hash included.

## License

[MIT](LICENSE)
