// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SweepBatchSwap} from "../src/SweepBatchSwap.sol";
import {SweepPermit2Batcher} from "../src/SweepPermit2Batcher.sol";
import {SweepDustSweeper} from "../src/SweepDustSweeper.sol";
import {SweepFeeCollector} from "../src/SweepFeeCollector.sol";
import {SweepVaultRouter} from "../src/SweepVaultRouter.sol";

contract TestToken is ERC20 {
    constructor(string memory n) ERC20(n, n) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev Router that takes `take` of tokenIn through the caller's allowance and pays `out` of tokenOut.
contract PartialFillRouter {
    address constant ETH = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    function swapToken(address tokenIn, uint256 take, address tokenOut, uint256 out) external {
        IERC20(tokenIn).transferFrom(msg.sender, address(this), take);
        _pay(tokenOut, msg.sender, out);
    }

    function swapEth(address tokenOut, uint256 out, uint256 giveBackEth) external payable {
        _pay(tokenOut, msg.sender, out);
        if (giveBackEth > 0) {
            (bool ok,) = msg.sender.call{value: giveBackEth}("");
            require(ok, "giveback");
        }
    }

    function _pay(address token, address to, uint256 amount) internal {
        if (token == ETH) {
            (bool ok,) = to.call{value: amount}("");
            require(ok, "eth");
        } else {
            TestToken(token).mint(to, amount);
        }
    }

    receive() external payable {}
}

/// @title SweepLeftoversTest
/// @notice Non-fork tests: output is a balance delta, ETH input needs msg.value, unspent input is refunded
contract SweepLeftoversTest is Test {
    address constant ETH = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    SweepBatchSwap bs;
    SweepPermit2Batcher batcher;
    SweepDustSweeper dust;
    SweepFeeCollector collector;
    PartialFillRouter router;
    TestToken tin;
    TestToken tout;

    address owner = makeAddr("owner");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address attacker = makeAddr("attacker");

    function setUp() public {
        vm.startPrank(owner);
        bs = new SweepBatchSwap(treasury, 50);
        batcher = new SweepPermit2Batcher(address(bs));
        collector = new SweepFeeCollector(treasury, 30);
        SweepVaultRouter vr = new SweepVaultRouter();
        dust = new SweepDustSweeper(address(bs), address(vr), address(collector));
        collector.setDepositorApproval(address(dust), true);
        router = new PartialFillRouter();
        bs.setRouterApproval(address(router), true);
        vm.stopPrank();

        tin = new TestToken("IN");
        tout = new TestToken("OUT");
        vm.deal(address(router), 100 ether);
    }

    function _swap(uint256 amountIn, uint256 take, uint256 out)
        internal
        view
        returns (SweepBatchSwap.SwapParams memory s)
    {
        s = SweepBatchSwap.SwapParams({
            tokenIn: address(tin),
            tokenOut: address(tout),
            amountIn: amountIn,
            minAmountOut: 0,
            router: address(router),
            routerData: abi.encodeCall(PartialFillRouter.swapToken, (address(tin), take, address(tout), out))
        });
    }

    function _ethSwap(uint256 amountIn, uint256 out, uint256 giveBack)
        internal
        view
        returns (SweepBatchSwap.SwapParams memory s)
    {
        s = SweepBatchSwap.SwapParams({
            tokenIn: ETH,
            tokenOut: address(tout),
            amountIn: amountIn,
            minAmountOut: 0,
            router: address(router),
            routerData: abi.encodeCall(PartialFillRouter.swapEth, (address(tout), out, giveBack))
        });
    }

    function _batch(SweepBatchSwap.SwapParams memory s, address recipient)
        internal
        view
        returns (SweepBatchSwap.BatchSwapParams memory p)
    {
        p.swaps = new SweepBatchSwap.SwapParams[](1);
        p.swaps[0] = s;
        p.outputToken = s.tokenOut;
        p.recipient = recipient;
        p.deadline = block.timestamp + 1;
    }

    // ---------------- SweepBatchSwap ----------------

    function test_batchSwap_doesNotPayOutBalanceItAlreadyHeld() public {
        tout.mint(address(bs), 1_000e18); // stuck from an earlier user
        tin.mint(attacker, 1e18);

        vm.startPrank(attacker);
        tin.approve(address(bs), 1e18);
        bs.batchSwap(_batch(_swap(1e18, 1e18, 10e18), attacker));
        vm.stopPrank();

        // recipient gets only the 10e18 the swap produced, minus the 0.5% fee
        assertEq(tout.balanceOf(attacker), 10e18 - (10e18 * 50) / 10_000);
        assertEq(tout.balanceOf(address(bs)), 1_000e18, "pre-existing balance untouched");
    }

    function test_batchSwap_ethInputCannotSpendContractBalance() public {
        vm.deal(address(bs), 5 ether); // stuck ETH
        vm.prank(attacker);
        vm.expectRevert();
        bs.batchSwap(_batch(_ethSwap(5 ether, 1e18, 0), attacker));
        assertEq(address(bs).balance, 5 ether);
    }

    function test_batchSwap_refundsUnusedMsgValue() public {
        vm.deal(attacker, 3 ether);
        vm.prank(attacker);
        bs.batchSwap{value: 3 ether}(_batch(_ethSwap(1 ether, 1e18, 0), attacker));
        assertEq(attacker.balance, 2 ether);
        assertEq(address(bs).balance, 0);
    }

    function test_batchSwap_refundsEthTheRouterGivesBack() public {
        vm.deal(attacker, 1 ether);
        vm.prank(attacker);
        bs.batchSwap{value: 1 ether}(_batch(_ethSwap(1 ether, 1e18, 0.4 ether), attacker));
        assertEq(attacker.balance, 0.4 ether);
        assertEq(address(bs).balance, 0);
    }

    function test_batchSwap_refundsPartiallyFilledInput() public {
        tin.mint(alice, 100e18);
        vm.startPrank(alice);
        tin.approve(address(bs), 100e18);
        bs.batchSwap(_batch(_swap(100e18, 60e18, 5e18), alice));
        vm.stopPrank();

        assertEq(tin.balanceOf(alice), 40e18);
        assertEq(tin.balanceOf(address(bs)), 0);
        assertEq(tin.allowance(address(bs), address(router)), 0, "router allowance cleared");
    }

    function test_batchSwap_rejectsSwapWhoseOutputIsNotTheBatchOutput() public {
        tin.mint(alice, 1e18);
        SweepBatchSwap.BatchSwapParams memory p = _batch(_swap(1e18, 1e18, 1e18), alice);
        p.outputToken = address(tin);
        vm.startPrank(alice);
        tin.approve(address(bs), 1e18);
        vm.expectRevert(SweepBatchSwap.InvalidParams.selector);
        bs.batchSwap(p);
        vm.stopPrank();
    }

    function test_singleSwap_refundsPartiallyFilledInputAndEth() public {
        tin.mint(alice, 100e18);
        vm.startPrank(alice);
        tin.approve(address(bs), 100e18);
        bs.singleSwap(_swap(100e18, 25e18, 4e18));
        vm.stopPrank();
        assertEq(tin.balanceOf(alice), 75e18);

        vm.deal(alice, 2 ether);
        vm.prank(alice);
        bs.singleSwap{value: 2 ether}(_ethSwap(1 ether, 1e18, 0));
        assertEq(alice.balance, 1 ether);
    }

    /// @dev For any stuck balance, fill ratio and output, the caller receives exactly output minus fee
    ///      and unspent input comes back in full: no value moves between users.
    function testFuzz_batchSwap_conservesValue(uint96 stuck, uint96 amountIn, uint96 take, uint96 out) public {
        amountIn = uint96(bound(amountIn, 1, type(uint96).max));
        take = uint96(bound(take, 0, amountIn));
        out = uint96(bound(out, 0, type(uint96).max));

        tout.mint(address(bs), stuck);
        tin.mint(alice, amountIn);
        vm.startPrank(alice);
        tin.approve(address(bs), amountIn);
        bs.batchSwap(_batch(_swap(amountIn, take, out), alice));
        vm.stopPrank();

        uint256 fee = (uint256(out) * 50) / 10_000;
        assertEq(tout.balanceOf(alice), uint256(out) - fee);
        assertEq(tout.balanceOf(treasury), fee);
        assertEq(tout.balanceOf(address(bs)), stuck);
        assertEq(tin.balanceOf(alice), uint256(amountIn) - take);
        assertEq(tin.balanceOf(address(bs)), 0);
    }

    // ---------------- SweepPermit2Batcher ----------------

    function test_executeSwapsOnly_cannotSpendTokensTheBatcherHolds() public {
        tin.mint(address(batcher), 100e18); // left behind by someone else
        SweepBatchSwap.SwapParams[] memory swaps = new SweepBatchSwap.SwapParams[](1);
        swaps[0] = _swap(100e18, 100e18, 50e18);

        vm.prank(attacker);
        vm.expectRevert();
        batcher.executeSwapsOnly(swaps, address(tout), 0, attacker, block.timestamp + 1);

        assertEq(tin.balanceOf(address(batcher)), 100e18);
        assertEq(tout.balanceOf(attacker), 0);
    }

    function test_executeSwapsOnly_usesCallersOwnAllowanceAndRefundsUnspent() public {
        tin.mint(alice, 100e18);
        tin.mint(address(batcher), 7e18); // unrelated funds must stay put
        SweepBatchSwap.SwapParams[] memory swaps = new SweepBatchSwap.SwapParams[](1);
        swaps[0] = _swap(100e18, 60e18, 20e18);

        vm.startPrank(alice);
        tin.approve(address(batcher), 100e18);
        uint256 total = batcher.executeSwapsOnly(swaps, address(tout), 0, alice, block.timestamp + 1);
        vm.stopPrank();

        assertEq(total, 20e18 - (20e18 * 50) / 10_000);
        assertEq(tout.balanceOf(alice), total);
        assertEq(tin.balanceOf(alice), 40e18, "unspent input refunded");
        assertEq(tin.balanceOf(address(batcher)), 7e18, "unrelated balance untouched");
    }

    function test_executeBatchWithERC2612_refundsUnspentInput() public {
        tin.mint(alice, 100e18);
        SweepBatchSwap.SwapParams[] memory swaps = new SweepBatchSwap.SwapParams[](1);
        swaps[0] = _swap(60e18, 30e18, 5e18);
        SweepPermit2Batcher.ERC2612Permit[] memory permits = new SweepPermit2Batcher.ERC2612Permit[](1);
        permits[0] = SweepPermit2Batcher.ERC2612Permit({
            token: address(tin),
            amount: 60e18,
            deadline: block.timestamp + 1,
            v: 27,
            r: bytes32(0),
            s: bytes32(0)
        });

        vm.startPrank(alice);
        tin.approve(address(batcher), 60e18); // permit() is not supported by the token: allowance path
        batcher.executeBatchWithERC2612(permits, swaps, address(tout), 0, alice, block.timestamp + 1);
        vm.stopPrank();

        assertEq(tin.balanceOf(alice), 70e18, "30 unspent of 60 pulled comes back");
        assertEq(tin.balanceOf(address(batcher)), 0);
    }

    // ---------------- SweepDustSweeper ----------------

    function _simple(SweepBatchSwap.SwapParams memory s, uint256 pull)
        internal
        view
        returns (SweepDustSweeper.SimpleSweepParams memory p)
    {
        p.swaps = new SweepBatchSwap.SwapParams[](1);
        p.swaps[0] = s;
        p.tokensIn = new address[](1);
        p.tokensIn[0] = s.tokenIn;
        p.amountsIn = new uint256[](1);
        p.amountsIn[0] = pull;
        p.outputToken = s.tokenOut;
        p.destination = SweepDustSweeper.SweepDestination.WALLET;
        p.recipient = alice;
        p.deadline = block.timestamp + 1;
    }

    function test_dustSweep_refundsUnspentInput() public {
        tin.mint(alice, 100e18);
        vm.startPrank(alice);
        tin.approve(address(dust), 100e18);
        dust.sweep(_simple(_swap(100e18, 40e18, 10e18), 100e18));
        vm.stopPrank();

        assertEq(tin.balanceOf(alice), 60e18);
        assertEq(tin.balanceOf(address(dust)), 0);
        assertEq(tin.balanceOf(address(bs)), 0);
    }

    function test_dustSweep_forwardsMsgValueForEthInput() public {
        vm.deal(alice, 2 ether);
        vm.prank(alice);
        SweepDustSweeper.SweepResult memory r = dust.sweep{value: 2 ether}(_simple(_ethSwap(1 ether, 10e18, 0), 0));

        assertGt(r.netOutput, 0);
        assertEq(tout.balanceOf(alice), r.netOutput);
        assertEq(alice.balance, 1 ether, "unused msg.value refunded");
        assertEq(address(dust).balance, 0);
        assertEq(address(bs).balance, 0);
    }

    function test_dustSweep_ethInputCannotSpendBatchSwapBalance() public {
        vm.deal(address(bs), 3 ether);
        vm.prank(attacker);
        vm.expectRevert();
        dust.sweep(_simple(_ethSwap(3 ether, 10e18, 0), 0));
        assertEq(address(bs).balance, 3 ether);
    }
}
