// Usage: node scripts/hash-agreement.js path/to/agreement.pdf
// Prints the keccak256 digest of the exact file bytes — the value to use as `agreementHash`.
const fs = require("fs");
const { keccak256 } = require("ethers");

const file = process.argv[2];
if (!file) {
  console.error("Usage: node scripts/hash-agreement.js <file>");
  process.exit(1);
}
const bytes = fs.readFileSync(file);
console.log(keccak256(bytes));
