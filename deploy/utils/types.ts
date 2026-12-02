export type Address = `0x${string}`;

export type Numeric = string | number | bigint;

export type ConfigData = {
  isMainChainFeeDistributor: boolean;
  accessManager: Address;
  wallets: {
    dao: Address;
  };
  tokens: {
    prl: Address;
    par?: Address;
    weth: Address;
    usdp?: Address;
  };
  rewardMerkleDistributor: {
    token: string;
    expiredRewardsRecipient: string;
  };
  feeDistributor: {
    feeToken: string;
    mainChain: string;
    destinationReceiver: Address;
    bridgeableToken: Address;
  };
  sprl1: {
    underlying: Address;
    feeReceiver: string;
    startPenaltyPercentage: Numeric;
    timeLockDuration: number;
  };
  // Legacy sPRL2, mainnet only.
  sprl2?: {
    permit2: Address;
    feeReceiver: string;
    startPenaltyPercentage: Numeric;
    timeLockDuration: number;
    balancerV3Router: Address;
    auraRewardsPool: Address;
    auraBoosterLite: Address;
    auraBPT: Address;
    balancerBPT: Address;
    rewardsTokens: Address[];
  };
  sprl2v2?: {
    permit2: Address;
    feeReceiver: string;
    startPenaltyPercentage: Numeric;
    timeLockDuration: number;
    balancerV3Router: Address;
    balancerBPT: Address;
  };
  sprl2v3?: {
    permit2: Address;
    feeReceiver: string;
    startPenaltyPercentage: Numeric;
    timeLockDuration: number;
    frontierRouter: Address;
    frontierBPT: Address;
  };
};
