// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";

/// @title SweepBatchSwap
/// @author Sweep Team
/// @notice Batch multiple ERC20 token swaps into a single transaction
/// @dev Supports 1inch, Uniswap, 0x, and generic DEX calldata
contract SweepBatchSwap is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using Address for address;

    // ============================================================
    // CONSTANTS
    // ============================================================

    /// @notice Native ETH address placeholder
    address public constant ETH_ADDRESS = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    /// @notice Maximum basis points (100%)
    uint256 public constant MAX_BPS = 10_000;

    /// @notice Maximum fee (5%)
    uint256 public constant MAX_FEE_BPS = 500;

    // ============================================================
    // STATE VARIABLES
    // ============================================================

    /// @notice Protocol fee in basis points
    uint256 public feeBps;

    /// @notice Fee collector address
    address public feeCollector;

    /// @notice Approved DEX routers
    mapping(address => bool) public approvedRouters;

    /// @notice Paused state
    bool public paused;

    // ============================================================
    // STRUCTS
    // ============================================================

    /// @notice Single swap parameters
    struct SwapParams {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint256 minAmountOut;
        address router;
        bytes routerData;
    }

    /// @notice Batch swap parameters
    struct BatchSwapParams {
        SwapParams[] swaps;
        address outputToken;
        address recipient;
        uint256 deadline;
    }

    // ============================================================
    // EVENTS
    // ============================================================

    event SwapExecuted(
        address indexed user,
        address indexed tokenIn,
        address indexed tokenOut,
        uint256 amountIn,
        uint256 amountOut,
        address router
    );

    event BatchSwapExecuted(
        address indexed user,
        uint256 swapCount,
        address outputToken,
        uint256 totalOutput,
        uint256 feeAmount
    );

    event RouterApproved(address indexed router, bool approved);
    event FeeUpdated(uint256 oldFee, uint256 newFee);
    event FeeCollectorUpdated(address indexed oldCollector, address indexed newCollector);
    event TokensRescued(address indexed token, address indexed to, uint256 amount);
    event Paused(bool isPaused);

    // ============================================================
    // ERRORS
    // ============================================================

    error InvalidRouter();
    error RouterNotApproved();
    error SwapFailed();
    error InsufficientOutput();
    error DeadlineExpired();
    error InvalidParams();
    error ContractPaused();
    error FeeTooHigh();
    error ZeroAddress();
    error ZeroAmount();
    error TransferFailed();
    error InsufficientETH();

    // ============================================================
    // MODIFIERS
    // ============================================================

    modifier whenNotPaused() {
        if (paused) revert ContractPaused();
        _;
    }

    modifier validDeadline(uint256 deadline) {
        if (block.timestamp > deadline) revert DeadlineExpired();
        _;
    }

    // ============================================================
    // CONSTRUCTOR
    // ============================================================

    constructor(address _feeCollector, uint256 _feeBps) Ownable(msg.sender) {
        if (_feeCollector == address(0)) revert ZeroAddress();
        if (_feeBps > MAX_FEE_BPS) revert FeeTooHigh();

        feeCollector = _feeCollector;
        feeBps = _feeBps;
    }

    // ============================================================
    // EXTERNAL FUNCTIONS
    // ============================================================

    /// @notice Execute a batch of swaps
    /// @dev Output is measured as the balance delta of `outputToken` across the call, so tokens or ETH
    ///      already held by this contract are never paid out. ETH inputs are paid from `msg.value`;
    ///      unused ETH and unspent ERC20 input (partial fills) are refunded to the caller.
    /// @param params Batch swap parameters
    /// @return totalOutput Total amount of output token received by the recipient after fees
    function batchSwap(BatchSwapParams calldata params)
        external
        payable
        nonReentrant
        whenNotPaused
        validDeadline(params.deadline)
        returns (uint256 totalOutput)
    {
        if (params.swaps.length == 0) revert InvalidParams();
        if (params.recipient == address(0)) revert ZeroAddress();

        uint256 swapCount = params.swaps.length;
        address outputToken = params.outputToken;

        // Balance excluding this call's msg.value, so ETH sent in is never counted as output
        uint256 outputBefore = _getBalance(outputToken) - (outputToken == ETH_ADDRESS ? msg.value : 0);
        uint256 ethBudget = msg.value;

        for (uint256 i = 0; i < swapCount;) {
            SwapParams calldata swap = params.swaps[i];
            if (swap.tokenOut != outputToken) revert InvalidParams();

            uint256 amountOut;
            (amountOut, ethBudget) = _executeSwap(swap, ethBudget);

            emit SwapExecuted(msg.sender, swap.tokenIn, swap.tokenOut, swap.amountIn, amountOut, swap.router);

            unchecked {
                ++i;
            }
        }

        _refundETH(ethBudget);

        totalOutput = _getBalance(outputToken) - outputBefore;

        // Take fee
        uint256 feeAmount = 0;
        if (feeBps > 0 && totalOutput > 0) {
            feeAmount = (totalOutput * feeBps) / MAX_BPS;
            totalOutput -= feeAmount;
            _transfer(outputToken, feeCollector, feeAmount);
        }

        // Transfer output to recipient
        if (totalOutput > 0) {
            _transfer(outputToken, params.recipient, totalOutput);
        }

        emit BatchSwapExecuted(msg.sender, swapCount, outputToken, totalOutput, feeAmount);
    }

    /// @notice Execute a single swap
    /// @param swap Swap parameters
    /// @return amountOut Amount of output token received by the caller after fees
    function singleSwap(SwapParams calldata swap)
        external
        payable
        nonReentrant
        whenNotPaused
        returns (uint256 amountOut)
    {
        uint256 ethBudget;
        (amountOut, ethBudget) = _executeSwap(swap, msg.value);
        _refundETH(ethBudget);

        // Take fee
        uint256 feeAmount = 0;
        if (feeBps > 0 && amountOut > 0) {
            feeAmount = (amountOut * feeBps) / MAX_BPS;
            amountOut -= feeAmount;
            _transfer(swap.tokenOut, feeCollector, feeAmount);
        }

        // Transfer to sender
        _transfer(swap.tokenOut, msg.sender, amountOut);

        emit SwapExecuted(msg.sender, swap.tokenIn, swap.tokenOut, swap.amountIn, amountOut, swap.router);
    }

    // ============================================================
    // INTERNAL FUNCTIONS
    // ============================================================

    /// @notice Execute a single swap internally
    /// @param swap Swap parameters
    /// @param ethBudget ETH from the caller's msg.value not yet committed to a swap
    /// @return amountOut Amount of tokenOut received (balance delta)
    /// @return ethBudgetAfter ETH left in the caller's budget after this swap
    function _executeSwap(SwapParams calldata swap, uint256 ethBudget)
        internal
        returns (uint256 amountOut, uint256 ethBudgetAfter)
    {
        if (!approvedRouters[swap.router]) revert RouterNotApproved();
        if (swap.amountIn == 0) revert ZeroAmount();
        if (swap.tokenIn == swap.tokenOut) revert InvalidParams();

        uint256 balanceBefore = _getBalance(swap.tokenOut);
        ethBudgetAfter = ethBudget;

        if (swap.tokenIn == ETH_ADDRESS) {
            // ETH input is paid from the caller's msg.value only, never from this contract's own balance
            if (swap.amountIn > ethBudget) revert InsufficientETH();
            ethBudgetAfter = ethBudget - swap.amountIn;

            uint256 ethBefore = address(this).balance - swap.amountIn;
            (bool ok,) = swap.router.call{value: swap.amountIn}(swap.routerData);
            if (!ok) revert SwapFailed();

            // ETH a router sends back on a partial fill returns to the caller's budget
            uint256 ethAfter = address(this).balance;
            if (ethAfter > ethBefore) ethBudgetAfter += ethAfter - ethBefore;
        } else {
            uint256 inputBefore = IERC20(swap.tokenIn).balanceOf(address(this));
            IERC20(swap.tokenIn).safeTransferFrom(msg.sender, address(this), swap.amountIn);

            // Approve exactly what this swap may take, and clear it afterwards
            IERC20(swap.tokenIn).forceApprove(swap.router, swap.amountIn);
            (bool ok,) = swap.router.call(swap.routerData);
            IERC20(swap.tokenIn).forceApprove(swap.router, 0);
            if (!ok) revert SwapFailed();

            // Refund input the router did not consume
            uint256 inputAfter = IERC20(swap.tokenIn).balanceOf(address(this));
            if (inputAfter > inputBefore) {
                IERC20(swap.tokenIn).safeTransfer(msg.sender, inputAfter - inputBefore);
            }
        }

        amountOut = _getBalance(swap.tokenOut) - balanceBefore;
        if (amountOut < swap.minAmountOut) revert InsufficientOutput();
    }

    /// @notice Return unused ETH to the caller
    /// @param amount Amount of ETH to refund
    function _refundETH(uint256 amount) internal {
        if (amount == 0) return;
        (bool success,) = msg.sender.call{value: amount}("");
        if (!success) revert TransferFailed();
    }

    /// @notice Get balance of token or ETH
    /// @param token Token address (ETH_ADDRESS for native)
    /// @return balance Current balance
    function _getBalance(address token) internal view returns (uint256 balance) {
        if (token == ETH_ADDRESS) {
            balance = address(this).balance;
        } else {
            balance = IERC20(token).balanceOf(address(this));
        }
    }

    /// @notice Transfer token or ETH
    /// @param token Token address (ETH_ADDRESS for native)
    /// @param to Recipient
    /// @param amount Amount to transfer
    function _transfer(address token, address to, uint256 amount) internal {
        if (amount == 0) return;
        
        if (token == ETH_ADDRESS) {
            (bool success,) = to.call{value: amount}("");
            if (!success) revert TransferFailed();
        } else {
            IERC20(token).safeTransfer(to, amount);
        }
    }

    // ============================================================
    // ADMIN FUNCTIONS
    // ============================================================

    /// @notice Approve or revoke a router
    /// @param router Router address
    /// @param approved Approval status
    function setRouterApproval(address router, bool approved) external onlyOwner {
        if (router == address(0)) revert ZeroAddress();
        approvedRouters[router] = approved;
        emit RouterApproved(router, approved);
    }

    /// @notice Batch approve routers
    /// @param routers Array of router addresses
    /// @param approved Approval status
    function setRouterApprovalBatch(address[] calldata routers, bool approved) external onlyOwner {
        for (uint256 i = 0; i < routers.length;) {
            if (routers[i] == address(0)) revert ZeroAddress();
            approvedRouters[routers[i]] = approved;
            emit RouterApproved(routers[i], approved);
            unchecked {
                ++i;
            }
        }
    }

    /// @notice Update protocol fee
    /// @param newFeeBps New fee in basis points
    function setFee(uint256 newFeeBps) external onlyOwner {
        if (newFeeBps > MAX_FEE_BPS) revert FeeTooHigh();
        uint256 oldFee = feeBps;
        feeBps = newFeeBps;
        emit FeeUpdated(oldFee, newFeeBps);
    }

    /// @notice Update fee collector
    /// @param newFeeCollector New fee collector address
    function setFeeCollector(address newFeeCollector) external onlyOwner {
        if (newFeeCollector == address(0)) revert ZeroAddress();
        address oldCollector = feeCollector;
        feeCollector = newFeeCollector;
        emit FeeCollectorUpdated(oldCollector, newFeeCollector);
    }

    /// @notice Pause/unpause the contract
    /// @param _paused New paused state
    function setPaused(bool _paused) external onlyOwner {
        paused = _paused;
        emit Paused(_paused);
    }

    /// @notice Rescue stuck tokens
    /// @param token Token address (ETH_ADDRESS for native)
    /// @param to Recipient
    /// @param amount Amount to rescue
    function rescueTokens(address token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        _transfer(token, to, amount);
        emit TokensRescued(token, to, amount);
    }

    // ============================================================
    // VIEW FUNCTIONS
    // ============================================================

    /// @notice Check if a router is approved
    /// @param router Router address
    /// @return approved Approval status
    function isRouterApproved(address router) external view returns (bool) {
        return approvedRouters[router];
    }

    /// @notice Calculate fee for an amount
    /// @param amount Input amount
    /// @return fee Fee amount
    function calculateFee(uint256 amount) external view returns (uint256 fee) {
        return (amount * feeBps) / MAX_BPS;
    }

    // ============================================================
    // RECEIVE FUNCTION
    // ============================================================

    /// @notice Receive ETH
    receive() external payable {}
}
