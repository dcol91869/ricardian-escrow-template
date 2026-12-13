// Deploys the EscrowFactory (and, through it, the MilestoneEscrow implementation).
//   npx hardhat run scripts/deploy.js --network sepolia
const hre = require("hardhat");

async function main() {
  const factory = await hre.ethers.deployContract("EscrowFactory");
  await factory.waitForDeployment();
  console.log("EscrowFactory:  ", await factory.getAddress());
  console.log("Implementation: ", await factory.implementation());
}

main().catch((err) => {
  console.error(err);
  process.exitCode = 1;
});
