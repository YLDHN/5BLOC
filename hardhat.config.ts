import type { HardhatUserConfig } from "hardhat/config";
import hardhatToolboxViemPlugin from "@nomicfoundation/hardhat-toolbox-viem";

// Graine des tests aleatoires : rejouer un echec avec FUZZ_SEED=0x... npx hardhat test
const fuzzSeed = process.env.FUZZ_SEED;

const config: HardhatUserConfig = {
  plugins: [hardhatToolboxViemPlugin],
  solidity: {
    profiles: {
      default: {
        version: "0.8.28",
        settings: { optimizer: { enabled: true, runs: 200 } },
      },
      production: {
        version: "0.8.28",
        settings: { optimizer: { enabled: true, runs: 200 } },
      },
    },
  },
  test: {
    solidity: {
      fuzz: { runs: 256, ...(fuzzSeed ? { seed: fuzzSeed } : {}) },
      invariant: { runs: 64, depth: 60, failOnRevert: false },
    },
  },
  networks: {
    localhost: { type: "http", chainType: "l1", url: "http://127.0.0.1:8545" },
  },
};

export default config;
