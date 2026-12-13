// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/**
 * @title  MilestoneEscrow
 * @notice A Ricardian-style milestone escrow. The binding legal terms live in a
 *         human-readable agreement (e.g. a PDF on IPFS). This contract stores the
 *         agreement's cryptographic hash and URI, records each party's on-chain
 *         assent to that exact hash, and enforces the payment mechanics:
 *
 *         - Payer funds the full contract price up front (ETH or an ERC-20).
 *         - Payee accepts the agreement by signing its hash on-chain.
 *         - For each milestone, the payee marks delivery; the payer approves,
 *           disputes, or is deemed to accept after the review period.
 *         - If a milestone is not delivered by its deadline, the payer may reclaim it.
 *         - Disputes are resolved by a named arbiter, who may split the milestone
 *           between the parties and take a fixed fee (in basis points).
 *
 *         Funds are paid out via a pull pattern (`withdraw`) so that a reverting
 *         recipient can never block the escrow.
 *
 * @dev    Deployed as EIP-1167 minimal proxies by {EscrowFactory}. The
 *         implementation contract's initializer is disabled in the constructor.
 *
 *         TEMPLATE ONLY — NOT AUDITED. See README for legal and security notes.
 */
contract MilestoneEscrow is Initializable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ─────────────────────────────────────────────────────────────── Types ──

    enum EscrowState {
        AwaitingFunding, // initialised, not yet funded by payer
        AwaitingAcceptance, // funded, payee has not yet signed the agreement hash
        Active, // both parties have assented; milestones in progress
        Closed, // every milestone settled
        Cancelled // payer cancelled before payee acceptance; funds returned
    }

    enum MilestoneStatus {
        Pending, // awaiting delivery
        Delivered, // payee claims delivery; review period running
        Released, // paid to payee (approved or deemed accepted)
        Refunded, // returned to payer (missed deadline)
        Disputed, // awaiting arbiter decision
        Resolved // arbiter has split the funds
    }

    struct Milestone {
        uint128 amount;
        uint64 deadline; // unix time by which delivery must be marked
        uint64 deliveredAt; // unix time delivery was marked (0 if not)
        MilestoneStatus status;
        string description; // short label; full scope is in the legal agreement
        string evidenceURI; // payee's delivery evidence
    }

    struct InitParams {
        address payer;
        address payee;
        address arbiter;
        address token; // address(0) = native ETH
        bytes32 agreementHash; // keccak256 / sha256 digest of the legal agreement
        string agreementURI; // e.g. ipfs://<cid>
        uint64 reviewPeriod; // seconds the payer has to approve or dispute a delivery
        uint16 arbiterFeeBps; // fee taken from a disputed milestone (max 1000 = 10%)
        uint128[] amounts;
        uint64[] deadlines;
        string[] descriptions;
    }

    // ─────────────────────────────────────────────────────────── Constants ──

    uint16 public constant MAX_ARBITER_FEE_BPS = 1_000; // 10%
    uint16 public constant BPS = 10_000;
    uint256 public constant MAX_MILESTONES = 50;

    // ────────────────────────────────────────────────────────────── Storage ──

    address public payer;
    address public payee;
    address public arbiter;
    address public token;
    bytes32 public agreementHash;
    string public agreementURI;
    uint64 public reviewPeriod;
    uint16 public arbiterFeeBps;

    EscrowState public state;
    uint256 public totalAmount;
    uint256 public settledCount;

    Milestone[] private _milestones;

    /// @notice Amounts owed to each address, claimable via {withdraw}.
    mapping(address => uint256) public credits;

    // ─────────────────────────────────────────────────────────────── Events ──

    event Initialized(address indexed payer, address indexed payee, address indexed arbiter, bytes32 agreementHash);
    event Funded(address indexed payer, uint256 amount);
    event AgreementAccepted(address indexed party, bytes32 agreementHash);
    event Cancelled(address indexed payer);
    event MilestoneDelivered(uint256 indexed id, string evidenceURI);
    event MilestoneReleased(uint256 indexed id, uint256 amount, bool deemed);
    event MilestoneRefunded(uint256 indexed id, uint256 amount);
    event DisputeRaised(uint256 indexed id, address indexed by, string reasonURI);
    event DisputeResolved(uint256 indexed id, uint256 toPayee, uint256 toPayer, uint256 fee, string rulingURI);
    event Withdrawn(address indexed account, uint256 amount);
    event EscrowClosed();

    // ─────────────────────────────────────────────────────────────── Errors ──

    error NotPayer();
    error NotPayee();
    error NotArbiter();
    error NotParty();
    error InvalidParams();
    error WrongState(EscrowState expected, EscrowState actual);
    error WrongMilestoneStatus(uint256 id, MilestoneStatus actual);
    error HashMismatch();
    error IncorrectPayment();
    error DeadlinePassed(uint256 id);
    error DeadlineNotPassed(uint256 id);
    error ReviewPeriodRunning(uint256 id);
    error NothingToWithdraw();
    error EthTransferFailed();

    // ──────────────────────────────────────────────────────────── Modifiers ──

    modifier onlyPayer() {
        if (msg.sender != payer) revert NotPayer();
        _;
    }

    modifier onlyPayee() {
        if (msg.sender != payee) revert NotPayee();
        _;
    }

    modifier onlyArbiter() {
        if (msg.sender != arbiter) revert NotArbiter();
        _;
    }

    modifier inState(EscrowState expected) {
        if (state != expected) revert WrongState(expected, state);
        _;
    }

    // ──────────────────────────────────────────────────────── Construction ──

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(InitParams calldata p) external initializer {
        uint256 n = p.amounts.length;
        if (
            p.payer == address(0) || p.payee == address(0) || p.arbiter == address(0) || p.payer == p.payee
                || p.arbiter == p.payer || p.arbiter == p.payee || p.agreementHash == bytes32(0) || n == 0
                || n > MAX_MILESTONES || p.deadlines.length != n || p.descriptions.length != n
                || p.arbiterFeeBps > MAX_ARBITER_FEE_BPS || p.reviewPeriod == 0
        ) revert InvalidParams();

        payer = p.payer;
        payee = p.payee;
        arbiter = p.arbiter;
        token = p.token;
        agreementHash = p.agreementHash;
        agreementURI = p.agreementURI;
        reviewPeriod = p.reviewPeriod;
        arbiterFeeBps = p.arbiterFeeBps;

        uint256 total;
        for (uint256 i; i < n; ++i) {
            if (p.amounts[i] == 0 || p.deadlines[i] <= block.timestamp) revert InvalidParams();
            total += p.amounts[i];
            _milestones.push(
                Milestone({
                    amount: p.amounts[i],
                    deadline: p.deadlines[i],
                    deliveredAt: 0,
                    status: MilestoneStatus.Pending,
                    description: p.descriptions[i],
                    evidenceURI: ""
                })
            );
        }
        totalAmount = total;
        state = EscrowState.AwaitingFunding;

        emit Initialized(p.payer, p.payee, p.arbiter, p.agreementHash);
    }

    // ───────────────────────────────────────────────── Formation & funding ──

    /**
     * @notice Payer deposits the full contract price. Funding constitutes the
     *         payer's on-chain assent to `agreementHash`, which must be supplied
     *         to prove the payer is assenting to the correct document.
     */
    function fund(bytes32 hash) external payable onlyPayer inState(EscrowState.AwaitingFunding) nonReentrant {
        if (hash != agreementHash) revert HashMismatch();
        if (token == address(0)) {
            if (msg.value != totalAmount) revert IncorrectPayment();
        } else {
            if (msg.value != 0) revert IncorrectPayment();
            IERC20 t = IERC20(token);
            uint256 before = t.balanceOf(address(this));
            t.safeTransferFrom(msg.sender, address(this), totalAmount);
            // Reject fee-on-transfer / rebasing tokens that would leave the escrow under-collateralised.
            if (t.balanceOf(address(this)) - before != totalAmount) revert IncorrectPayment();
        }
        state = EscrowState.AwaitingAcceptance;
        emit Funded(msg.sender, totalAmount);
        emit AgreementAccepted(msg.sender, hash);
    }

    /// @notice Payee signs the agreement hash on-chain, activating the escrow.
    function acceptAgreement(bytes32 hash) external onlyPayee inState(EscrowState.AwaitingAcceptance) {
        if (hash != agreementHash) revert HashMismatch();
        state = EscrowState.Active;
        emit AgreementAccepted(msg.sender, hash);
    }

    /// @notice Payer may withdraw the offer (and the deposit) before the payee accepts.
    function cancel() external onlyPayer {
        if (state == EscrowState.AwaitingAcceptance) {
            credits[payer] += totalAmount;
        } else if (state != EscrowState.AwaitingFunding) {
            revert WrongState(EscrowState.AwaitingAcceptance, state);
        }
        state = EscrowState.Cancelled;
        emit Cancelled(msg.sender);
    }

    // ───────────────────────────────────────────────────── Performance flow ──

    function markDelivered(uint256 id, string calldata evidenceURI)
        external
        onlyPayee
        inState(EscrowState.Active)
    {
        Milestone storage m = _milestone(id, MilestoneStatus.Pending);
        if (block.timestamp > m.deadline) revert DeadlinePassed(id);
        m.status = MilestoneStatus.Delivered;
        m.deliveredAt = uint64(block.timestamp);
        m.evidenceURI = evidenceURI;
        emit MilestoneDelivered(id, evidenceURI);
    }

    /// @notice Payer approves a delivered milestone, releasing it to the payee.
    function approve(uint256 id) external onlyPayer inState(EscrowState.Active) {
        Milestone storage m = _milestone(id, MilestoneStatus.Delivered);
        _release(id, m, false);
    }

    /// @notice After the review period lapses without approval or dispute, the
    ///         delivery is deemed accepted and the payee may claim payment.
    function claimDeemedAcceptance(uint256 id) external onlyPayee inState(EscrowState.Active) {
        Milestone storage m = _milestone(id, MilestoneStatus.Delivered);
        if (block.timestamp < uint256(m.deliveredAt) + reviewPeriod) revert ReviewPeriodRunning(id);
        _release(id, m, true);
    }

    /// @notice Payer reclaims a milestone the payee failed to deliver by its deadline.
    function reclaimOverdue(uint256 id) external onlyPayer inState(EscrowState.Active) {
        Milestone storage m = _milestone(id, MilestoneStatus.Pending);
        if (block.timestamp <= m.deadline) revert DeadlineNotPassed(id);
        m.status = MilestoneStatus.Refunded;
        credits[payer] += m.amount;
        emit MilestoneRefunded(id, m.amount);
        _settle();
    }

    // ───────────────────────────────────────────────────────────── Disputes ──

    /**
     * @notice Either party may refer a milestone to the arbiter.
     *         - Payer: while Delivered and within the review period, or while Pending.
     *         - Payee: while Pending or Delivered (e.g. payer obstructing delivery).
     */
    function raiseDispute(uint256 id, string calldata reasonURI) external inState(EscrowState.Active) {
        if (msg.sender != payer && msg.sender != payee) revert NotParty();
        if (id >= _milestones.length) revert InvalidParams();
        Milestone storage m = _milestones[id];
        if (m.status == MilestoneStatus.Delivered) {
            if (msg.sender == payer && block.timestamp >= uint256(m.deliveredAt) + reviewPeriod) {
                revert WrongMilestoneStatus(id, m.status); // deemed accepted; too late to dispute
            }
        } else if (m.status != MilestoneStatus.Pending) {
            revert WrongMilestoneStatus(id, m.status);
        }
        m.status = MilestoneStatus.Disputed;
        emit DisputeRaised(id, msg.sender, reasonURI);
    }

    /**
     * @notice Arbiter determines a disputed milestone.
     * @param payeeShareBps Share of the post-fee amount awarded to the payee (0–10000).
     * @param rulingURI     Pointer to the arbiter's written reasons.
     */
    function resolveDispute(uint256 id, uint16 payeeShareBps, string calldata rulingURI)
        external
        onlyArbiter
        inState(EscrowState.Active)
    {
        if (payeeShareBps > BPS) revert InvalidParams();
        Milestone storage m = _milestone(id, MilestoneStatus.Disputed);
        uint256 amount = m.amount;
        uint256 fee = (amount * arbiterFeeBps) / BPS;
        uint256 net = amount - fee;
        uint256 toPayee = (net * payeeShareBps) / BPS;
        uint256 toPayer = net - toPayee;

        m.status = MilestoneStatus.Resolved;
        credits[arbiter] += fee;
        credits[payee] += toPayee;
        credits[payer] += toPayer;

        emit DisputeResolved(id, toPayee, toPayer, fee, rulingURI);
        _settle();
    }

    // ───────────────────────────────────────────────────────────── Payouts ──

    /// @notice Withdraw any amount credited to the caller.
    function withdraw() external nonReentrant {
        uint256 amount = credits[msg.sender];
        if (amount == 0) revert NothingToWithdraw();
        credits[msg.sender] = 0;
        if (token == address(0)) {
            (bool ok,) = payable(msg.sender).call{value: amount}("");
            if (!ok) revert EthTransferFailed();
        } else {
            IERC20(token).safeTransfer(msg.sender, amount);
        }
        emit Withdrawn(msg.sender, amount);
    }

    // ─────────────────────────────────────────────────────────────── Views ──

    function milestoneCount() external view returns (uint256) {
        return _milestones.length;
    }

    function getMilestone(uint256 id) external view returns (Milestone memory) {
        return _milestones[id];
    }

    // ──────────────────────────────────────────────────────────── Internal ──

    function _milestone(uint256 id, MilestoneStatus expected) private view returns (Milestone storage m) {
        if (id >= _milestones.length) revert InvalidParams();
        m = _milestones[id];
        if (m.status != expected) revert WrongMilestoneStatus(id, m.status);
    }

    function _release(uint256 id, Milestone storage m, bool deemed) private {
        m.status = MilestoneStatus.Released;
        credits[payee] += m.amount;
        emit MilestoneReleased(id, m.amount, deemed);
        _settle();
    }

    function _settle() private {
        if (++settledCount == _milestones.length) {
            state = EscrowState.Closed;
            emit EscrowClosed();
        }
    }
}
