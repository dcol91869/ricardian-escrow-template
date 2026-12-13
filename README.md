# Ricardian Milestone Escrow — Smart Contract Template

A Solidity template for milestone-based service agreements in which **the legal agreement governs and the smart contract enforces the payment mechanics**. The contract stores the hash of a human-readable agreement, records each party's on-chain assent to that exact hash, and holds the contract price in escrow until each milestone is approved, deemed accepted, reclaimed or determined by an arbiter.

> ⚠️ **Template only — not audited.** Do not use with real funds without an independent security audit and legal review of the accompanying agreement for the relevant jurisdiction. Nothing in this repository is legal advice.

## How it works

```
 Payer                       Escrow                          Payee            Arbiter
   │  fund(hash) + price ──►  AwaitingAcceptance
   │                              │  ◄── acceptAgreement(hash)
   │                           Active
   │                              │  ◄── markDelivered(id, evidence)
   │  approve(id) ──────────►  Released ──► credit payee
   │      … or silence for reviewPeriod ──► claimDeemedAcceptance(id)
   │  reclaimOverdue(id) ───►  Refunded ──► credit payer   (deadline missed)
   │  raiseDispute(id) ─────►  Disputed  ◄── raiseDispute(id)
   │                              │  ◄────────────────────────── resolveDispute(id, payeeBps, ruling)
   │                           Resolved ──► credit payee / payer / arbiter fee
   └── withdraw() ◄──────────── pull payments ──────────────► withdraw()
```

| Legal concept | On-chain mechanism |
|---|---|
| Offer & acceptance | Payer funds with `fund(hash)`; payee signs with `acceptAgreement(hash)`. Both must match `agreementHash`. |
| Incorporation of terms | `agreementHash` + `agreementURI` (e.g. IPFS) bind the code to one exact document version. |
| Revocation of offer | Payer may `cancel()` and recover the deposit until the payee accepts. |
| Performance / delivery | `markDelivered(id, evidenceURI)` before the milestone deadline. |
| Acceptance & deemed acceptance | `approve(id)`, or `claimDeemedAcceptance(id)` after `reviewPeriod` of silence. |
| Non-performance | `reclaimOverdue(id)` once the deadline passes without delivery. |
| Dispute resolution (expert/arbitral determination) | `raiseDispute` → `resolveDispute(id, payeeShareBps, rulingURI)`, fee capped at 10%. |

### Design choices

- **Ricardian link** — code never paraphrases the contract; it points to it by hash. Courts and parties read the prose; the chain proves which prose both parties signed.
- **Pull payments** — all payouts accrue to `credits` and are claimed via `withdraw()`, so a reverting recipient can't freeze the escrow.
- **Full up-front collateral** — `fund` requires the exact total. Fee-on-transfer/rebasing ERC-20s are rejected.
- **Clone factory** — `EscrowFactory` deploys EIP-1167 minimal proxies, so each new agreement costs a fraction of a full deployment.
- **Immutable once deployed** — no owner, admin, pause or upgrade path. Parties, arbiter and terms cannot be changed after initialisation.
- **OpenZeppelin v5** — `SafeERC20`, `ReentrancyGuard`, `Initializable`, `Clones`.

## Repository layout

```
contracts/
  MilestoneEscrow.sol     core escrow logic
  EscrowFactory.sol       clone factory + registry
  mocks/MockERC20.sol     test-only token
scripts/
  deploy.js               deploy the factory
  hash-agreement.js       compute agreementHash for a file
test/
  MilestoneEscrow.test.js 16 tests: formation, performance, disputes, ERC-20, access control
```

## Quick start

```bash
npm install
npx hardhat compile
npx hardhat test
REPORT_GAS=true npx hardhat test   # with gas report
```

### Creating an agreement

1. Finalise the legal agreement (PDF or Markdown), pin it to IPFS.
2. Hash the exact file: `node scripts/hash-agreement.js agreement.pdf`
3. Call `EscrowFactory.createEscrow` with:

```js
{
  payer, payee, arbiter,
  token: ethers.ZeroAddress,          // or an ERC-20 like USDC
  agreementHash: "0x…",               // from step 2
  agreementURI: "ipfs://…",
  reviewPeriod: 7 * 24 * 60 * 60,     // seconds
  arbiterFeeBps: 500,                 // 5%, max 1000
  amounts:      [parseEther("1"), parseEther("2")],
  deadlines:    [t1, t2],             // unix timestamps
  descriptions: ["Design", "Build"],
}
```

4. Payer approves (ERC-20 only) and calls `fund(agreementHash)`; payee calls `acceptAgreement(agreementHash)`.

### Deploying

```bash
cp .env.example .env   # fill in RPC URL, deployer key, Etherscan key
npx hardhat run scripts/deploy.js --network sepolia
```

## Drafting the accompanying legal agreement

The prose agreement should, at minimum:

- Identify the parties **and their wallet addresses**, and the arbiter.
- Describe each milestone's scope and acceptance criteria, matching the on-chain amounts and deadlines.
- State that the on-chain review period operates as a **deemed-acceptance** clause.
- Appoint the arbiter, define their mandate (expert determination vs arbitration), and state that the `resolveDispute` ruling is final and binding, or subject to appeal, as intended.
- Address governing law and forum, what happens on bugs or chain failure, and which instrument prevails on conflict (usually the prose).
- Deal with electronic signature/assent — e.g. that calling `fund`/`acceptAgreement` with the hash constitutes execution — and consider local e-transactions legislation (e.g. *Electronic Transactions Act 1999* (Cth) / *Electronic Transactions Act 2000* (NSW)).
- Cover tax, AML/CTF and sanctions obligations where digital assets are used.

## Security notes and known limitations

- Not audited. Run Slither/Mythril and obtain an independent audit before production use.
- `block.timestamp` is used for deadlines; validators can skew it by a few seconds — irrelevant at day-scale periods but don't rely on second precision.
- The arbiter is trusted. Consider a multisig, a DAO, or an on-chain arbitration protocol (e.g. Kleros) as the arbiter address.
- No partial funding, milestone amendments, or mutual-termination function — add these if your agreement contemplates variation.
- Funds stranded by lost keys cannot be recovered; there is deliberately no admin backdoor.

## Licence

MIT — see [LICENSE](LICENSE).
