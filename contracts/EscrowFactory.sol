// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {MilestoneEscrow} from "./MilestoneEscrow.sol";

/**
 * @title  EscrowFactory
 * @notice Deploys cheap EIP-1167 clones of {MilestoneEscrow}, one per agreement.
 */
contract EscrowFactory {
    address public immutable implementation;
    address[] public escrows;

    event EscrowCreated(
        address indexed escrow, address indexed payer, address indexed payee, address arbiter, bytes32 agreementHash
    );

    constructor() {
        implementation = address(new MilestoneEscrow());
    }

    function createEscrow(MilestoneEscrow.InitParams calldata p) external returns (address escrow) {
        escrow = Clones.clone(implementation);
        MilestoneEscrow(payable(escrow)).initialize(p);
        escrows.push(escrow);
        emit EscrowCreated(escrow, p.payer, p.payee, p.arbiter, p.agreementHash);
    }

    function escrowCount() external view returns (uint256) {
        return escrows.length;
    }
}
