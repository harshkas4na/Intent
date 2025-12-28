// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.20;

import "../lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import "../lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import "../lib/openzeppelin-contracts/contracts/utils/math/Math.sol";
import "../lib/v2-periphery/contracts/interfaces/IUniswapV2Router02.sol";
import "../lib/v2-core/contracts/interfaces/IUniswapV2Pair.sol";
import "./RescuableBase.sol";

/**
 * @title UniswapDCATWAPOrder
 * @notice DCA (Dollar Cost Averaging) TWAP order system for individual users
 * @dev Each user deploys their own instance for complete control and privacy
 * @dev Executes periodic buys at regular intervals to average out price volatility
 */
contract UniswapDCATWAPOrder is RescuableBase {
    using SafeERC20 for IERC20;

    // Events
    event DCAOrderCreated(
        uint256 indexed orderId,
        address indexed pair,
        address tokenSpend,
        address tokenBuy,
        uint256 totalAmount,
        uint256 intervalAmount,
        uint256 intervalDuration,
        uint256 totalIntervals,
        uint256 startTime
    );

    event DCAOrderExecuted(
        uint256 indexed orderId,
        uint256 indexed executionCount,
        uint256 amountIn,
        uint256 amountOut,
        uint256 timestamp
    );

    event DCAOrderCompleted(uint256 indexed orderId, uint256 totalExecutions, uint256 totalAmountSpent, uint256 totalAmountReceived);

    event DCAOrderCancelled(uint256 indexed orderId, uint256 executionsCompleted, uint256 amountRefunded);
    event DCAOrderPaused(uint256 indexed orderId);
    event DCAOrderResumed(uint256 indexed orderId);

    error OrderNotActive(uint256 orderId);
    error IntervalNotReached(uint256 orderId, uint256 nextExecutionTime);
    error AllIntervalsCompleted(uint256 orderId);
    error InsufficientBalanceOrAllowance(uint256 orderId);
    error SwapExecutionFailed(uint256 orderId);
    error InvalidIntervalDuration();
    error InvalidTotalIntervals();
    error InvalidAmount();

    // Order status enum
    enum OrderStatus {
        Active,
        Paused,
        Cancelled,
        Completed
    }

    // DCA Order struct
    struct DCAOrder {
        uint256 id;
        address pair;
        address tokenSpend; // Token to spend (e.g., USDC)
        address tokenBuy; // Token to buy (e.g., ETH)
        uint256 totalAmount; // Total amount to spend across all intervals
        uint256 intervalAmount; // Amount to spend per interval
        uint256 intervalDuration; // Time between executions (in seconds)
        uint256 totalIntervals; // Total number of intervals
        uint256 executedIntervals; // Number of intervals executed so far
        uint256 startTime; // When the DCA starts
        uint256 lastExecutionTime; // Last time an interval was executed
        OrderStatus status;
        uint256 totalAmountSpent; // Track total spent
        uint256 totalAmountReceived; // Track total tokens received
        uint256 createdAt;
        uint256 completedAt;
    }

    // State variables
    address public immutable owner;
    IUniswapV2Router02 public immutable router;

    DCAOrder[] public dcaOrders;
    uint256 public nextOrderId;

    // Configuration
    uint256 private constant DEADLINE_OFFSET = 300; // 5 minutes
    uint256 private constant MIN_AMOUNT = 1000; // Minimum amount to prevent dust
    uint256 private constant MIN_INTERVAL_DURATION = 60; // Minimum 1 minute between executions
    uint256 private constant MAX_INTERVAL_DURATION = 365 days; // Maximum 1 year between executions
    uint256 private constant MIN_INTERVALS = 2; // At least 2 intervals for DCA to make sense
    uint256 private constant MAX_INTERVALS = 1000; // Maximum intervals to prevent gas issues

    // Execution window tolerance (allows execution slightly early to account for block times)
    uint256 private constant EXECUTION_WINDOW_TOLERANCE = 60; // 1 minute tolerance

    // Modifiers
    modifier onlyOwner() {
        require(msg.sender == owner, "Only owner can call this");
        _;
    }

    modifier validOrder(uint256 orderId) {
        require(orderId < dcaOrders.length, "Order does not exist");
        _;
    }

    constructor(address _owner, address _router) {
        owner = _owner;
        router = IUniswapV2Router02(_router);
    }

    /**
     * @notice Creates a new DCA order
     * @param pair The Uniswap V2 pair address
     * @param tokenSpend Token to spend (must match one of the pair tokens)
     * @param totalAmount Total amount to spend across all intervals
     * @param intervalDuration Time between executions (in seconds)
     * @param totalIntervals Total number of intervals
     * @param startTime When to start the DCA (0 for immediate start)
     */
    function createDCAOrder(
        address pair,
        address tokenSpend,
        uint256 totalAmount,
        uint256 intervalDuration,
        uint256 totalIntervals,
        uint256 startTime
    ) external onlyOwner returns (uint256) {
        require(pair != address(0), "Invalid pair address");
        
        if (totalAmount < MIN_AMOUNT) revert InvalidAmount();
        if (intervalDuration < MIN_INTERVAL_DURATION || intervalDuration > MAX_INTERVAL_DURATION) {
            revert InvalidIntervalDuration();
        }
        if (totalIntervals < MIN_INTERVALS || totalIntervals > MAX_INTERVALS) {
            revert InvalidTotalIntervals();
        }

        // Get token addresses from pair
        address token0 = IUniswapV2Pair(pair).token0();
        address token1 = IUniswapV2Pair(pair).token1();

        // Determine which token we're buying
        address tokenBuy;
        if (tokenSpend == token0) {
            tokenBuy = token1;
        } else if (tokenSpend == token1) {
            tokenBuy = token0;
        } else {
            revert("Token spend must be one of the pair tokens");
        }

        // Calculate amount per interval
        uint256 intervalAmount = totalAmount / totalIntervals;
        require(intervalAmount >= MIN_AMOUNT, "Interval amount too small");

        // Verify user has sufficient balance
        require(IERC20(tokenSpend).balanceOf(owner) >= totalAmount, "Insufficient balance");

        // Verify user has approved sufficient amount
        require(IERC20(tokenSpend).allowance(owner, address(this)) >= totalAmount, "Insufficient allowance");

        // Verify the pair is valid and has liquidity
        (uint112 reserve0, uint112 reserve1,) = IUniswapV2Pair(pair).getReserves();
        require(reserve0 > 0 && reserve1 > 0, "Pair has no liquidity");

        // Set start time (current time if 0 or in the past)
        uint256 effectiveStartTime = startTime;
        if (effectiveStartTime == 0 || effectiveStartTime < block.timestamp) {
            effectiveStartTime = block.timestamp;
        }

        // Create the order
        uint256 orderId = nextOrderId;
        dcaOrders.push(
            DCAOrder({
                id: orderId,
                pair: pair,
                tokenSpend: tokenSpend,
                tokenBuy: tokenBuy,
                totalAmount: totalAmount,
                intervalAmount: intervalAmount,
                intervalDuration: intervalDuration,
                totalIntervals: totalIntervals,
                executedIntervals: 0,
                startTime: effectiveStartTime,
                lastExecutionTime: 0,
                status: OrderStatus.Active,
                totalAmountSpent: 0,
                totalAmountReceived: 0,
                createdAt: block.timestamp,
                completedAt: 0
            })
        );

        nextOrderId++;

        emit DCAOrderCreated(
            orderId,
            pair,
            tokenSpend,
            tokenBuy,
            totalAmount,
            intervalAmount,
            intervalDuration,
            totalIntervals,
            effectiveStartTime
        );

        return orderId;
    }

    /**
     * @notice Executes the next interval of a DCA order
     * @dev Can be called by anyone (permissionless execution)
     * @param orderId The ID of the order to execute
     */
    function executeDCAInterval(uint256 orderId) external validOrder(orderId) {
        DCAOrder storage order = dcaOrders[orderId];

        // Check order status
        if (order.status != OrderStatus.Active) {
            revert OrderNotActive(orderId);
        }

        // Check if all intervals are completed
        if (order.executedIntervals >= order.totalIntervals) {
            revert AllIntervalsCompleted(orderId);
        }

        // Calculate next execution time
        uint256 nextExecutionTime;
        if (order.executedIntervals == 0) {
            // First execution
            nextExecutionTime = order.startTime;
        } else {
            // Subsequent executions
            nextExecutionTime = order.lastExecutionTime + order.intervalDuration;
        }

        // Check if enough time has passed (with small tolerance)
        if (block.timestamp < nextExecutionTime - EXECUTION_WINDOW_TOLERANCE) {
            revert IntervalNotReached(orderId, nextExecutionTime);
        }

        // Check owner still has sufficient balance and allowance
        uint256 ownerBalance = IERC20(order.tokenSpend).balanceOf(owner);
        uint256 ownerAllowance = IERC20(order.tokenSpend).allowance(owner, address(this));

        uint256 executeAmount = order.intervalAmount;
        
        // For the last interval, use remaining amount to handle rounding
        if (order.executedIntervals == order.totalIntervals - 1) {
            executeAmount = order.totalAmount - order.totalAmountSpent;
        }

        if (ownerBalance < executeAmount || ownerAllowance < executeAmount) {
            revert InsufficientBalanceOrAllowance(orderId);
        }

        if (executeAmount < MIN_AMOUNT) {
            revert InsufficientBalanceOrAllowance(orderId);
        }

        // Execute the swap
        uint256 amountOut = _executeSwap(order, executeAmount);

        // Update order state
        order.executedIntervals++;
        order.lastExecutionTime = block.timestamp;
        order.totalAmountSpent += executeAmount;
        order.totalAmountReceived += amountOut;

        emit DCAOrderExecuted(orderId, order.executedIntervals, executeAmount, amountOut, block.timestamp);

        // Check if order is complete
        if (order.executedIntervals >= order.totalIntervals) {
            order.status = OrderStatus.Completed;
            order.completedAt = block.timestamp;
            emit DCAOrderCompleted(orderId, order.executedIntervals, order.totalAmountSpent, order.totalAmountReceived);
        }
    }

    /**
     * @notice Cancels a DCA order and refunds remaining balance
     * @param orderId The ID of the order to cancel
     */
    function cancelDCAOrder(uint256 orderId) external onlyOwner validOrder(orderId) {
        DCAOrder storage order = dcaOrders[orderId];
        require(order.status == OrderStatus.Active || order.status == OrderStatus.Paused, "Cannot cancel order");

        uint256 remainingAmount = order.totalAmount - order.totalAmountSpent;
        
        order.status = OrderStatus.Cancelled;
        
        emit DCAOrderCancelled(orderId, order.executedIntervals, remainingAmount);
    }

    /**
     * @notice Pauses a DCA order
     * @param orderId The ID of the order to pause
     */
    function pauseDCAOrder(uint256 orderId) external onlyOwner validOrder(orderId) {
        DCAOrder storage order = dcaOrders[orderId];
        require(order.status == OrderStatus.Active, "Order is not active");

        order.status = OrderStatus.Paused;
        emit DCAOrderPaused(orderId);
    }

    /**
     * @notice Resumes a paused DCA order
     * @param orderId The ID of the order to resume
     */
    function resumeDCAOrder(uint256 orderId) external onlyOwner validOrder(orderId) {
        DCAOrder storage order = dcaOrders[orderId];
        require(order.status == OrderStatus.Paused, "Order is not paused");

        order.status = OrderStatus.Active;
        emit DCAOrderResumed(orderId);
    }

    /**
     * @notice Gets all order IDs
     * @return Array of all order IDs
     */
    function getAllOrders() external view returns (uint256[] memory) {
        uint256[] memory allOrderIds = new uint256[](dcaOrders.length);
        for (uint256 i = 0; i < dcaOrders.length; i++) {
            allOrderIds[i] = i;
        }
        return allOrderIds;
    }

    /**
     * @notice Gets active order IDs
     * @return Array of active order IDs
     */
    function getActiveOrders() external view returns (uint256[] memory) {
        uint256 activeCount = 0;

        // Count active orders
        for (uint256 i = 0; i < dcaOrders.length; i++) {
            if (dcaOrders[i].status == OrderStatus.Active) {
                activeCount++;
            }
        }

        // Build active orders array
        uint256[] memory activeOrders = new uint256[](activeCount);
        uint256 index = 0;

        for (uint256 i = 0; i < dcaOrders.length; i++) {
            if (dcaOrders[i].status == OrderStatus.Active) {
                activeOrders[index] = i;
                index++;
            }
        }

        return activeOrders;
    }

    /**
     * @notice Gets executable order IDs (orders ready to execute)
     * @return Array of executable order IDs
     */
    function getExecutableOrders() external view returns (uint256[] memory) {
        uint256 executableCount = 0;

        // Count executable orders
        for (uint256 i = 0; i < dcaOrders.length; i++) {
            if (_isOrderExecutable(i)) {
                executableCount++;
            }
        }

        // Build executable orders array
        uint256[] memory executableOrders = new uint256[](executableCount);
        uint256 index = 0;

        for (uint256 i = 0; i < dcaOrders.length; i++) {
            if (_isOrderExecutable(i)) {
                executableOrders[index] = i;
                index++;
            }
        }

        return executableOrders;
    }

    /**
     * @notice Gets the next execution time for an order
     * @param orderId The order ID
     * @return Next execution timestamp (0 if order is not active or completed)
     */
    function getNextExecutionTime(uint256 orderId) external view validOrder(orderId) returns (uint256) {
        DCAOrder storage order = dcaOrders[orderId];

        if (order.status != OrderStatus.Active || order.executedIntervals >= order.totalIntervals) {
            return 0;
        }

        if (order.executedIntervals == 0) {
            return order.startTime;
        } else {
            return order.lastExecutionTime + order.intervalDuration;
        }
    }

    /**
     * @notice Gets the average price paid for a completed or ongoing DCA order
     * @param orderId The order ID
     * @return Average price (amount of tokenBuy received per unit of tokenSpend)
     */
    function getAveragePrice(uint256 orderId) external view validOrder(orderId) returns (uint256) {
        DCAOrder storage order = dcaOrders[orderId];
        
        if (order.totalAmountSpent == 0) {
            return 0;
        }

        return Math.mulDiv(order.totalAmountReceived, 1e18, order.totalAmountSpent);
    }

    /**
     * @notice Gets detailed order information
     * @param orderId The order ID
     * @return Order struct
     */
    function getOrderDetails(uint256 orderId) external view validOrder(orderId) returns (DCAOrder memory) {
        return dcaOrders[orderId];
    }

    /**
     * @notice Checks if an order is executable
     * @param orderId The order ID
     * @return Whether the order can be executed now
     */
    function isOrderExecutable(uint256 orderId) external view validOrder(orderId) returns (bool) {
        return _isOrderExecutable(orderId);
    }

    /**
     * @notice Internal function to check if an order is executable
     */
    function _isOrderExecutable(uint256 orderId) internal view returns (bool) {
        DCAOrder storage order = dcaOrders[orderId];

        // Must be active
        if (order.status != OrderStatus.Active) {
            return false;
        }

        // Must have intervals remaining
        if (order.executedIntervals >= order.totalIntervals) {
            return false;
        }

        // Calculate next execution time
        uint256 nextExecutionTime;
        if (order.executedIntervals == 0) {
            nextExecutionTime = order.startTime;
        } else {
            nextExecutionTime = order.lastExecutionTime + order.intervalDuration;
        }

        // Check if enough time has passed (with tolerance)
        if (block.timestamp < nextExecutionTime - EXECUTION_WINDOW_TOLERANCE) {
            return false;
        }

        // Check owner has sufficient balance and allowance
        uint256 executeAmount = order.intervalAmount;
        if (order.executedIntervals == order.totalIntervals - 1) {
            executeAmount = order.totalAmount - order.totalAmountSpent;
        }

        uint256 ownerBalance = IERC20(order.tokenSpend).balanceOf(owner);
        uint256 ownerAllowance = IERC20(order.tokenSpend).allowance(owner, address(this));

        return ownerBalance >= executeAmount && ownerAllowance >= executeAmount && executeAmount >= MIN_AMOUNT;
    }

    /**
     * @notice Internal function to execute a swap
     */
    function _executeSwap(DCAOrder memory order, uint256 amount) internal returns (uint256 amountOut) {
        IERC20 tokenSpend = IERC20(order.tokenSpend);
        IERC20 tokenBuy = IERC20(order.tokenBuy);

        // Transfer tokens from owner to contract
        tokenSpend.safeTransferFrom(owner, address(this), amount);

        // Approve router
        tokenSpend.forceApprove(address(router), amount);

        // Execute swap
        address[] memory path = new address[](2);
        path[0] = order.tokenSpend;
        path[1] = order.tokenBuy;

        uint256[] memory amounts =
            router.swapExactTokensForTokens(amount, 0, path, address(this), block.timestamp + DEADLINE_OFFSET);

        // Transfer received tokens to owner
        amountOut = amounts[1];
        tokenBuy.safeTransfer(owner, amountOut);

        return amountOut;
    }

    /**
     * @notice Returns the owner address as the rescue recipient
     */
    function _rescueRecipient() internal view override returns (address) {
        return owner;
    }

    function rescueETH(uint256 amount) external override onlyOwner {
        require(amount > 0, "Amount must be greater than 0");
        _rescueETH(amount);
    }

    function rescueAllETH() external override onlyOwner {
        _rescueETH(0);
    }

    function rescueERC20(address token, uint256 amount) external override onlyOwner {
        require(amount > 0, "Amount must be greater than 0");
        _rescueERC20(token, amount);
    }

    function rescueAllERC20(address token) external override onlyOwner {
        _rescueERC20(token, 0);
    }
}
