const { expect } = require("chai");
const { ethers } = require("hardhat");
const { time, loadFixture } = require("@nomicfoundation/hardhat-toolbox/network-helpers");

const ETH = ethers.ZeroAddress;
const DAY = 24 * 60 * 60;
const REVIEW = 7 * DAY;
const FEE_BPS = 500; // 5%
const AGREEMENT = ethers.keccak256(ethers.toUtf8Bytes("Services Agreement v1.0 — full legal prose"));
const URI = "ipfs://bafy-agreement";

const State = { AwaitingFunding: 0n, AwaitingAcceptance: 1n, Active: 2n, Closed: 3n, Cancelled: 4n };
const MS = { Pending: 0n, Delivered: 1n, Released: 2n, Refunded: 3n, Disputed: 4n, Resolved: 5n };

async function deployFixture() {
  const [payer, payee, arbiter, stranger] = await ethers.getSigners();
  const factory = await ethers.deployContract("EscrowFactory");
  const token = await ethers.deployContract("MockERC20");
  const now = await time.latest();

  const params = (overrides = {}) => ({
    payer: payer.address,
    payee: payee.address,
    arbiter: arbiter.address,
    token: ETH,
    agreementHash: AGREEMENT,
    agreementURI: URI,
    reviewPeriod: REVIEW,
    arbiterFeeBps: FEE_BPS,
    amounts: [ethers.parseEther("1"), ethers.parseEther("2")],
    deadlines: [now + 30 * DAY, now + 60 * DAY],
    descriptions: ["Design", "Build"],
    ...overrides,
  });

  async function create(overrides) {
    const tx = await factory.createEscrow(params(overrides));
    const rc = await tx.wait();
    const log = rc.logs.map((l) => factory.interface.parseLog(l)).find((l) => l && l.name === "EscrowCreated");
    return ethers.getContractAt("MilestoneEscrow", log.args.escrow);
  }

  async function active(overrides) {
    const e = await create(overrides);
    await e.connect(payer).fund(AGREEMENT, { value: await e.totalAmount() });
    await e.connect(payee).acceptAgreement(AGREEMENT);
    return e;
  }

  return { factory, token, payer, payee, arbiter, stranger, params, create, active };
}

describe("EscrowFactory", () => {
  it("deploys clones and records them", async () => {
    const { factory, create } = await loadFixture(deployFixture);
    const e = await create();
    expect(await factory.escrowCount()).to.equal(1n);
    expect(await factory.escrows(0)).to.equal(await e.getAddress());
    expect(await e.totalAmount()).to.equal(ethers.parseEther("3"));
    expect(await e.milestoneCount()).to.equal(2n);
  });

  it("implementation cannot be initialised directly", async () => {
    const { factory, params } = await loadFixture(deployFixture);
    const impl = await ethers.getContractAt("MilestoneEscrow", await factory.implementation());
    await expect(impl.initialize(params())).to.be.revertedWithCustomError(impl, "InvalidInitialization");
  });

  it("clones cannot be re-initialised", async () => {
    const { create, params } = await loadFixture(deployFixture);
    const e = await create();
    await expect(e.initialize(params())).to.be.revertedWithCustomError(e, "InvalidInitialization");
  });

  it("rejects invalid parameters", async () => {
    const { factory, params, payer } = await loadFixture(deployFixture);
    const bad = [
      { payee: payer.address },
      { arbiterFeeBps: 1001 },
      { agreementHash: ethers.ZeroHash },
      { amounts: [] , deadlines: [], descriptions: [] },
      { amounts: [0n, 1n] },
      { deadlines: [1, 2] },
      { reviewPeriod: 0 },
      { descriptions: ["only one"] },
    ];
    for (const o of bad) {
      await expect(factory.createEscrow(params(o))).to.be.reverted;
    }
  });
});

describe("Formation", () => {
  it("requires the correct hash and exact amount to fund", async () => {
    const { create, payer, payee } = await loadFixture(deployFixture);
    const e = await create();
    const total = await e.totalAmount();
    await expect(e.connect(payee).fund(AGREEMENT, { value: total })).to.be.revertedWithCustomError(e, "NotPayer");
    await expect(e.connect(payer).fund(ethers.ZeroHash, { value: total })).to.be.revertedWithCustomError(e, "HashMismatch");
    await expect(e.connect(payer).fund(AGREEMENT, { value: total - 1n })).to.be.revertedWithCustomError(e, "IncorrectPayment");
    await expect(e.connect(payer).fund(AGREEMENT, { value: total }))
      .to.emit(e, "Funded").and.to.emit(e, "AgreementAccepted").withArgs(payer.address, AGREEMENT);
    expect(await e.state()).to.equal(State.AwaitingAcceptance);
  });

  it("payee assent activates the escrow", async () => {
    const { create, payer, payee } = await loadFixture(deployFixture);
    const e = await create();
    await e.connect(payer).fund(AGREEMENT, { value: await e.totalAmount() });
    await expect(e.connect(payee).acceptAgreement(ethers.ZeroHash)).to.be.revertedWithCustomError(e, "HashMismatch");
    await e.connect(payee).acceptAgreement(AGREEMENT);
    expect(await e.state()).to.equal(State.Active);
  });

  it("payer can cancel and recover funds before acceptance, but not after", async () => {
    const { create, active, payer } = await loadFixture(deployFixture);
    const e = await create();
    const total = await e.totalAmount();
    await e.connect(payer).fund(AGREEMENT, { value: total });
    await e.connect(payer).cancel();
    expect(await e.state()).to.equal(State.Cancelled);
    await expect(e.connect(payer).withdraw()).to.changeEtherBalances([payer, e], [total, -total]);

    const e2 = await active();
    await expect(e2.connect(payer).cancel()).to.be.revertedWithCustomError(e2, "WrongState");
  });
});

describe("Performance", () => {
  it("delivery → approval → payee withdraws", async () => {
    const { active, payer, payee } = await loadFixture(deployFixture);
    const e = await active();
    await expect(e.connect(payee).markDelivered(0, "ipfs://evidence")).to.emit(e, "MilestoneDelivered");
    await expect(e.connect(payer).approve(0)).to.emit(e, "MilestoneReleased").withArgs(0, ethers.parseEther("1"), false);
    await expect(e.connect(payee).withdraw()).to.changeEtherBalance(payee, ethers.parseEther("1"));
    expect((await e.getMilestone(0)).status).to.equal(MS.Released);
  });

  it("deemed acceptance after the review period", async () => {
    const { active, payee } = await loadFixture(deployFixture);
    const e = await active();
    await e.connect(payee).markDelivered(0, "ipfs://evidence");
    await expect(e.connect(payee).claimDeemedAcceptance(0)).to.be.revertedWithCustomError(e, "ReviewPeriodRunning");
    await time.increase(REVIEW);
    await expect(e.connect(payee).claimDeemedAcceptance(0)).to.emit(e, "MilestoneReleased").withArgs(0, ethers.parseEther("1"), true);
  });

  it("payer reclaims an overdue milestone; late delivery is blocked", async () => {
    const { active, payer, payee } = await loadFixture(deployFixture);
    const e = await active();
    await expect(e.connect(payer).reclaimOverdue(0)).to.be.revertedWithCustomError(e, "DeadlineNotPassed");
    await time.increase(31 * DAY);
    await expect(e.connect(payee).markDelivered(0, "late")).to.be.revertedWithCustomError(e, "DeadlinePassed");
    await e.connect(payer).reclaimOverdue(0);
    expect(await e.credits(payer.address)).to.equal(ethers.parseEther("1"));
  });

  it("closes once every milestone settles", async () => {
    const { active, payer, payee } = await loadFixture(deployFixture);
    const e = await active();
    await e.connect(payee).markDelivered(0, "a");
    await e.connect(payer).approve(0);
    await e.connect(payee).markDelivered(1, "b");
    await expect(e.connect(payer).approve(1)).to.emit(e, "EscrowClosed");
    expect(await e.state()).to.equal(State.Closed);
    await e.connect(payee).withdraw();
    expect(await ethers.provider.getBalance(await e.getAddress())).to.equal(0n);
  });

  it("enforces roles", async () => {
    const { active, payer, stranger } = await loadFixture(deployFixture);
    const e = await active();
    await expect(e.connect(payer).markDelivered(0, "x")).to.be.revertedWithCustomError(e, "NotPayee");
    await expect(e.connect(stranger).approve(0)).to.be.revertedWithCustomError(e, "NotPayer");
    await expect(e.connect(stranger).raiseDispute(0, "x")).to.be.revertedWithCustomError(e, "NotParty");
    await expect(e.connect(stranger).withdraw()).to.be.revertedWithCustomError(e, "NothingToWithdraw");
  });
});

describe("Disputes", () => {
  it("arbiter splits a disputed milestone net of fee", async () => {
    const { active, payer, payee, arbiter } = await loadFixture(deployFixture);
    const e = await active();
    await e.connect(payee).markDelivered(1, "ipfs://evidence");
    await e.connect(payer).raiseDispute(1, "ipfs://defects");
    await expect(e.connect(payer).approve(1)).to.be.revertedWithCustomError(e, "WrongMilestoneStatus");
    await expect(e.connect(payer).resolveDispute(1, 5000, "x")).to.be.revertedWithCustomError(e, "NotArbiter");

    // 2 ETH, 5% fee = 0.1; net 1.9; payee 60% = 1.14; payer 0.76
    await expect(e.connect(arbiter).resolveDispute(1, 6000, "ipfs://ruling"))
      .to.emit(e, "DisputeResolved")
      .withArgs(1, ethers.parseEther("1.14"), ethers.parseEther("0.76"), ethers.parseEther("0.1"), "ipfs://ruling");
    expect(await e.credits(arbiter.address)).to.equal(ethers.parseEther("0.1"));
    expect(await e.credits(payee.address)).to.equal(ethers.parseEther("1.14"));
    expect(await e.credits(payer.address)).to.equal(ethers.parseEther("0.76"));
  });

  it("payer cannot dispute after deemed acceptance", async () => {
    const { active, payer, payee } = await loadFixture(deployFixture);
    const e = await active();
    await e.connect(payee).markDelivered(0, "a");
    await time.increase(REVIEW);
    await expect(e.connect(payer).raiseDispute(0, "late")).to.be.revertedWithCustomError(e, "WrongMilestoneStatus");
  });

  it("payee can dispute a pending milestone", async () => {
    const { active, payee } = await loadFixture(deployFixture);
    const e = await active();
    await expect(e.connect(payee).raiseDispute(0, "ipfs://obstruction")).to.emit(e, "DisputeRaised");
    expect((await e.getMilestone(0)).status).to.equal(MS.Disputed);
  });
});

describe("ERC-20 escrow", () => {
  it("funds, releases and withdraws in tokens", async () => {
    const { factory, token, params, payer, payee } = await loadFixture(deployFixture);
    const tx = await factory.createEscrow(params({ token: await token.getAddress(), amounts: [1_000_000n, 2_000_000n] }));
    const rc = await tx.wait();
    const addr = rc.logs.map((l) => factory.interface.parseLog(l)).find((l) => l?.name === "EscrowCreated").args.escrow;
    const e = await ethers.getContractAt("MilestoneEscrow", addr);

    await token.mint(payer.address, 3_000_000n);
    await token.connect(payer).approve(addr, 3_000_000n);
    await expect(e.connect(payer).fund(AGREEMENT, { value: 1 })).to.be.revertedWithCustomError(e, "IncorrectPayment");
    await e.connect(payer).fund(AGREEMENT);
    expect(await token.balanceOf(addr)).to.equal(3_000_000n);

    await e.connect(payee).acceptAgreement(AGREEMENT);
    await e.connect(payee).markDelivered(0, "a");
    await e.connect(payer).approve(0);
    await expect(e.connect(payee).withdraw()).to.changeTokenBalance(token, payee, 1_000_000n);
  });
});
