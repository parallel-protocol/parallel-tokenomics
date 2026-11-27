import assert from "assert";
import { deployScript, artifacts } from "@rocketh";

import { checkAddressValid } from "../../utils";

const contractName = "sPRL2Migrator";

// Wires the migrator to the canonical sPRL2 (legacy) and sPRL2V2 deployments, read through rocketh. It skips chains
// without the legacy sPRL2. rocketh runs scripts in path order, so in a fresh run this one comes before sPRL2V2: it then
// throws rather than skipping. No `dependencies` entry, so deploying the migrator never reruns the sPRL2V2 script.
export default deployScript(
  async ({ namedAccounts, name, deploy, getOrNull }) => {
    const { deployer } = namedAccounts;
    assert(deployer, "Missing deployer account");
    console.log(`Network: ${name}\nDeployer: ${deployer}\nDeploying: ${contractName}`);

    const sprl2Deployment = getOrNull("sPRL2");
    const sprl2v2Deployment = getOrNull("sPRL2V2");
    if (!sprl2Deployment) {
      console.log(`No sPRL2 deployment on ${name}, skipping ${contractName}`);
      return;
    }
    if (!sprl2v2Deployment) throw new Error(`No sPRL2V2 deployment on ${name}: deploy sPRL2V2 before ${contractName}`);
    const sprl2 = checkAddressValid(sprl2Deployment.address, "sPRL2 deployment");
    const sprl2v2 = checkAddressValid(sprl2v2Deployment.address, "sPRL2V2 deployment");

    console.log(`Using sPRL2 (legacy): ${sprl2}`);
    console.log(`Using sPRL2V2:        ${sprl2v2}`);

    const contract = await deploy(contractName, {
      account: deployer,
      artifact: artifacts.sPRL2Migrator,
      args: [sprl2, sprl2v2],
    });

    console.log(`Deployed ${contractName}, network: ${name}, address: ${contract.address}`);
  },
  {
    tags: [contractName],
  },
);
