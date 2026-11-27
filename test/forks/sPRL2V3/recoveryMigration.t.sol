// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.25;

import { Test } from "@forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

import { sPRL2V2 } from "contracts/sPRL/sPRL2V2.sol";
import { sPRL2V3 } from "contracts/sPRL/sPRL2V3.sol";
import { IPermit2 } from "contracts/interfaces/IPermit2.sol";

interface IPoolLike {
    function getVault() external view returns (IVaultLike);
}

interface IVaultLike {
    struct TokenInfo {
        uint8 tokenType;
        address rateProvider;
        bool paysYieldFees;
    }

    function getPoolTokenInfo(address pool)
        external
        view
        returns (IERC20[] memory tokens, TokenInfo[] memory, uint256[] memory balancesRaw, uint256[] memory);
    function isPoolPaused(address pool) external view returns (bool);
    function isPoolInRecoveryMode(address pool) external view returns (bool);
    function enableRecoveryMode(address pool) external;
}

interface IBalancerRouterRecovery {
    function removeLiquidityRecovery(
        address pool,
        uint256 exactBptAmountIn,
        uint256[] memory minAmountsOut
    )
        external
        payable
        returns (uint256[] memory amountsOut);
}

interface IFrontierRouterSwap {
    function swapSingleTokenExactIn(
        address pool,
        IERC20 tokenIn,
        IERC20 tokenOut,
        uint256 exactAmountIn,
        uint256 minAmountOut,
        uint256 deadline,
        bool wethIsEth,
        bytes calldata userData
    )
        external
        payable
        returns (uint256 amountOut);
}

interface ILegacySPRL2 {
    function emergencyWithdraw(uint256 amount) external;
    function BPT() external view returns (IERC20);
    function balanceOf(address) external view returns (uint256);
}

/// @notice Migration from sPRL2V2 to the live sPRL2V3 now that Balancer has paused the sPRL2V2 pools, on a fork of the
/// latest block. The proportional exit of sPRL2V2 (withdrawPRLAndWeth) reverts on a paused pool, so the DAO Safe
/// enables recovery mode on the paused Balancer pool, pauses sPRL2V2 and cancels its penalty, and each user takes
/// their BPT out of sPRL2V2, exits the pool in recovery mode and deposits the PRL and WETH into sPRL2V3.
abstract contract RecoveryMigration_Fork_Test is Test {
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant FRONTIER_ROUTER = 0xB3C45499aa0ad2fF5d586E7d473C75d5781c557B;
    uint256 constant SLIPPAGE_BPS = 200;
    uint256 constant ALIGN_TOLERANCE = 0.001e18;

    sPRL2V2 from;
    sPRL2V3 to;
    IERC20 prl;
    IERC20 weth;
    IERC20 sourcePool;
    IVaultLike balancerVault;
    address balancerRouter;
    address dao;
    address[] holders;

    function _fork() internal virtual;
    function _config() internal view virtual returns (address source, address destination, address daoWallet);
    function _holders() internal view virtual returns (address[] memory);

    function setUp() public {
        _fork();
        (address source, address destination, address daoWallet) = _config();
        from = sPRL2V2(payable(source));
        to = sPRL2V3(payable(destination));
        dao = daoWallet;
        holders = _holders();
        prl = from.PRL();
        weth = IERC20(address(from.WETH()));
        sourcePool = from.BPT();
        balancerVault = IPoolLike(address(sourcePool)).getVault();
        balancerRouter = address(from.BALANCER_ROUTER());

        assertTrue(balancerVault.isPoolPaused(address(sourcePool)), "Balancer pool paused");
        assertEq(address(to.PRL()), address(prl));
        assertEq(address(to.WETH()), address(weth));

        _alignDestinationPrice();

        /// @dev The sunset batch, as the DAO Safe runs it: recovery mode on the paused Balancer pool, pause sPRL2V2
        /// for emergencyWithdraw, cancel the penalty for pending requests.
        assertFalse(balancerVault.isPoolInRecoveryMode(address(sourcePool)));
        vm.startPrank(dao);
        balancerVault.enableRecoveryMode(address(sourcePool));
        from.pause();
        from.updateStartPenaltyPercentage(0);
        vm.stopPrank();
        assertTrue(balancerVault.isPoolInRecoveryMode(address(sourcePool)));
    }

    function test_fork_RecoveryMigration_AllHolders() external {
        address feeReceiver = from.feeReceiver();
        uint256 feeReceiverBpt = sourcePool.balanceOf(feeReceiver);
        uint256 supplyBefore = to.totalSupply();
        uint256 totalShares;
        uint256 migrated;
        for (uint256 i; i < holders.length; ++i) {
            address user = holders[i];
            uint256 amount = from.balanceOf(user);
            if (amount == 0) continue;
            uint256 price = _sourcePrice();

            vm.prank(user);
            from.emergencyWithdraw(amount);
            assertEq(from.balanceOf(user), 0);

            (uint256 prlOut, uint256 wethOut) = _exitRecovery(user, amount);
            (uint256 shares, uint256 prlRefund, uint256 wethRefund) = _enter(user, prlOut, wethOut);
            totalShares += shares;
            ++migrated;

            uint256 valueBefore = Math.mulDiv(prlOut, price, 1e18) + wethOut;
            uint256 valueAfter = _destinationValue(shares, price) + Math.mulDiv(prlRefund, price, 1e18) + wethRefund;
            assertApproxEqRel(valueAfter, valueBefore, 0.0001e18);
        }
        assertGt(migrated, 0);
        assertEq(sourcePool.balanceOf(feeReceiver), feeReceiverBpt, "no penalty taken");
        assertEq(to.totalSupply() - supplyBefore, totalShares);
    }

    /// @dev A request made before the sunset leaves without fee: cancelWithdrawalRequests works while sPRL2V2 is
    /// paused and mints the shares back, then emergencyWithdraw takes them all.
    function test_fork_RecoveryMigration_PendingRequest() external {
        address user = holders[0];
        uint256 amount = from.balanceOf(user);
        vm.prank(dao);
        from.unpause();
        uint256 id = from.userVsNextID(user);
        vm.prank(user);
        from.requestWithdraw(amount);
        vm.prank(dao);
        from.pause();
        assertEq(from.balanceOf(user), 0);

        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.startPrank(user);
        from.cancelWithdrawalRequests(ids);
        assertEq(from.balanceOf(user), amount);
        from.emergencyWithdraw(amount);
        vm.stopPrank();
        assertEq(sourcePool.balanceOf(user), amount);

        (uint256 prlOut, uint256 wethOut) = _exitRecovery(user, amount);
        (uint256 shares,,) = _enter(user, prlOut, wethOut);
        assertGt(shares, 0);
    }

    /// @dev Once the market moves away from the frozen Balancer ratio, the migration still goes through: the min quote
    /// deposits what the Frontier pool accepts and refunds the leftover, and the holder keeps their value at the
    /// Frontier price.
    function test_fork_RecoveryMigration_FrontierOffBalancer() external {
        (, uint256 toWeth) = _poolBalances(address(to.BPT()));
        _swap(makeAddr("market"), weth, prl, toWeth / 20);
        assertGt(_priceDeviation(), 0.05e18);

        address user = holders[0];
        uint256 amount = from.balanceOf(user);
        vm.prank(user);
        from.emergencyWithdraw(amount);
        (uint256 prlOut, uint256 wethOut) = _exitRecovery(user, amount);

        uint256 price = _destinationPrice();
        (uint256 shares, uint256 prlRefund, uint256 wethRefund) = _enter(user, prlOut, wethOut);
        assertGt(shares, 0);
        assertGt(prlRefund, 0, "PRL over supplied at the Frontier price");

        uint256 valueBefore = Math.mulDiv(prlOut, price, 1e18) + wethOut;
        uint256 valueAfter = _destinationValue(shares, price) + Math.mulDiv(prlRefund, price, 1e18) + wethRefund;
        assertApproxEqRel(valueAfter, valueBefore, 0.0001e18);
    }

    /// @dev Recovery mode is permissionless on a paused pool, and enabling it twice reverts: if anyone enables it
    /// before the DAO batch runs, the batch must drop its first call.
    function test_fork_RecoveryMigration_EnableRecoveryModeTwiceReverts() external {
        vm.prank(makeAddr("anyone"));
        vm.expectRevert(abi.encodeWithSignature("PoolInRecoveryMode(address)", address(sourcePool)));
        balancerVault.enableRecoveryMode(address(sourcePool));
    }

    /// @dev The proportional exit that the original flow relies on reverts on the paused pool.
    function test_fork_RecoveryMigration_ProportionalExitReverts() external {
        address user = holders[0];
        uint256 amount = from.balanceOf(user);
        vm.prank(dao);
        from.unpause();
        uint256[] memory ids = new uint256[](1);
        ids[0] = from.userVsNextID(user);
        vm.startPrank(user);
        from.requestWithdraw(amount);
        /// @dev Even with the penalty accepted, the router's proportional exit hits the paused pool.
        uint256 maxPenalty = from.startPenaltyPercentage();
        vm.expectRevert(abi.encodeWithSignature("PoolPaused(address)", address(sourcePool)));
        from.withdrawPRLAndWeth(ids, 0, 0, maxPenalty);
        vm.stopPrank();
    }

    //-------------------------------------------
    // Helpers
    //-------------------------------------------

    /// @dev Exit the paused Balancer pool in recovery mode: proportional, no swap fee, no hook.
    function _exitRecovery(address _user, uint256 _bpt) internal returns (uint256 prlOut, uint256 wethOut) {
        uint256 prlBefore = prl.balanceOf(_user);
        uint256 wethBefore = weth.balanceOf(_user);
        vm.startPrank(_user);
        sourcePool.approve(balancerRouter, _bpt);
        IBalancerRouterRecovery(balancerRouter).removeLiquidityRecovery(address(sourcePool), _bpt, new uint256[](2));
        vm.stopPrank();
        prlOut = prl.balanceOf(_user) - prlBefore;
        wethOut = weth.balanceOf(_user) - wethBefore;
        assertGt(prlOut, 0);
        assertGt(wethOut, 0);
    }

    function _enter(
        address _user,
        uint256 _prlIn,
        uint256 _wethIn
    )
        internal
        returns (uint256 shares, uint256 prlRefund, uint256 wethRefund)
    {
        uint256 bptOut = _quoteJoin(_prlIn, _wethIn);
        uint256 prlBefore = prl.balanceOf(_user);
        uint256 wethBefore = weth.balanceOf(_user);
        vm.startPrank(_user);
        prl.approve(address(to), _prlIn);
        weth.approve(address(to), _wethIn);
        (, shares) = to.depositPRLAndWeth(_prlIn, _wethIn, bptOut, block.timestamp, 0, bytes32(0), bytes32(0));
        vm.stopPrank();
        assertEq(shares, bptOut);
        assertEq(to.balanceOf(_user), shares);
        prlRefund = prl.balanceOf(_user) - (prlBefore - _prlIn);
        wethRefund = weth.balanceOf(_user) - (wethBefore - _wethIn);
    }

    function _quoteJoin(uint256 _prlIn, uint256 _wethIn) internal view returns (uint256) {
        (uint256 toPrl, uint256 toWeth) = _poolBalances(address(to.BPT()));
        uint256 supply = to.BPT().totalSupply();
        /// @dev The recovery exit pays at the frozen Balancer ratio, so the deposit takes as much as the Frontier pool
        /// accepts at its own price and the contract refunds the leftover.
        uint256 bptOut = Math.min(Math.mulDiv(_prlIn, supply, toPrl), Math.mulDiv(_wethIn, supply, toWeth));
        return bptOut * (10_000 - SLIPPAGE_BPS) / 10_000;
    }

    function _destinationValue(uint256 _shares, uint256 _price) internal view returns (uint256) {
        (uint256 toPrl, uint256 toWeth) = _poolBalances(address(to.BPT()));
        return Math.mulDiv(Math.mulDiv(toPrl, _price, 1e18) + toWeth, _shares, to.BPT().totalSupply());
    }

    function _poolBalances(address _pool) internal view returns (uint256 prlBalance, uint256 wethBalance) {
        (IERC20[] memory tokens,, uint256[] memory balances,) = IPoolLike(_pool).getVault().getPoolTokenInfo(_pool);
        (prlBalance, wethBalance) = tokens[0] == prl ? (balances[0], balances[1]) : (balances[1], balances[0]);
    }

    function _sourcePrice() internal view returns (uint256) {
        (uint256 fromPrl, uint256 fromWeth) = _poolBalances(address(sourcePool));
        return Math.mulDiv(fromWeth, 4e18, fromPrl);
    }

    function _destinationPrice() internal view returns (uint256) {
        (uint256 toPrl, uint256 toWeth) = _poolBalances(address(to.BPT()));
        return Math.mulDiv(toWeth, 4e18, toPrl);
    }

    function _priceDeviation() internal view returns (uint256) {
        (uint256 fromPrl, uint256 fromWeth) = _poolBalances(address(sourcePool));
        (uint256 toPrl, uint256 toWeth) = _poolBalances(address(to.BPT()));
        uint256 toPrice = toWeth * fromPrl;
        uint256 fromPrice = fromWeth * toPrl;
        uint256 gap = toPrice > fromPrice ? toPrice - fromPrice : fromPrice - toPrice;
        return Math.mulDiv(gap, 1e18, fromPrice);
    }

    function _swap(address _who, IERC20 _tokenIn, IERC20 _tokenOut, uint256 _amountIn) internal returns (uint256) {
        deal(address(_tokenIn), _who, _amountIn);
        vm.startPrank(_who);
        _tokenIn.approve(PERMIT2, type(uint256).max);
        IPermit2(PERMIT2).approve(address(_tokenIn), FRONTIER_ROUTER, type(uint160).max, type(uint48).max);
        uint256 amountOut = IFrontierRouterSwap(FRONTIER_ROUTER)
            .swapSingleTokenExactIn(address(to.BPT()), _tokenIn, _tokenOut, _amountIn, 0, block.timestamp, false, "");
        vm.stopPrank();
        return amountOut;
    }

    function _alignDestinationPrice() internal {
        address arbitrageur = makeAddr("arbitrageur");
        for (uint256 i; i < 64; ++i) {
            (uint256 fromPrl, uint256 fromWeth) = _poolBalances(address(sourcePool));
            (uint256 toPrl, uint256 toWeth) = _poolBalances(address(to.BPT()));
            uint256 ratio = Math.mulDiv(toWeth * fromPrl, 1e18, fromWeth * toPrl);
            if (ratio > 1e18 - ALIGN_TOLERANCE / 2 && ratio < 1e18 + ALIGN_TOLERANCE / 2) break;
            if (ratio > 1e18) {
                uint256 f = Math.min((ratio - 1e18) / 5, 0.25e18);
                _swap(arbitrageur, prl, weth, Math.mulDiv(toPrl, f, 1e18));
            } else {
                uint256 g = Math.min((Math.mulDiv(1e18, 1e18, ratio) - 1e18) * 4 / 5, 0.25e18);
                _swap(arbitrageur, weth, prl, Math.mulDiv(toWeth, g, 1e18));
            }
        }
        assertLe(_priceDeviation(), ALIGN_TOLERANCE);
    }
}

contract RecoveryMigration_Mainnet_Fork_Test is RecoveryMigration_Fork_Test {
    function _fork() internal override {
        vm.createSelectFork("mainnet");
    }

    function _config() internal pure override returns (address, address, address) {
        return (
            0xa13BFA24b189271Ac00b148BE565D609AC847A4B,
            0x01a39e8cacE754F9609Ce823526f2670cbA53534,
            0x25Fc7ffa8f9da3582a36633d04804F0004706F9b
        );
    }

    /// @dev Legacy sPRL2 holders skip the sPRL2Migrator: the legacy vault is paused and holds the same BPT, so its
    /// emergencyWithdraw hands them the BPT that the recovery exit takes.
    function test_fork_RecoveryMigration_LegacyHolder() external {
        ILegacySPRL2 legacy = ILegacySPRL2(0xE8A2d848fE656E34A6caA35f375B42979e322135);
        assertEq(address(legacy.BPT()), address(sourcePool));
        address user = 0xFa1FC0Aaa7343ede77a967067e930031f4Cdd6A3;
        uint256 amount = legacy.balanceOf(user);
        assertGt(amount, 0);

        vm.prank(user);
        legacy.emergencyWithdraw(amount);
        assertEq(sourcePool.balanceOf(user), amount);

        (uint256 prlOut, uint256 wethOut) = _exitRecovery(user, amount);
        (uint256 shares,,) = _enter(user, prlOut, wethOut);
        assertGt(shares, 0);
    }

    function _holders() internal pure override returns (address[] memory h) {
        h = new address[](5);
        h[0] = 0x857F56db9E7f4a6d203998d9266327fcB6F08cF2;
        h[1] = 0x05f9658C0Be31c975CCa99Ab77418Bd53812418E;
        h[2] = 0xBabB038737A7Ae0DcA02075E79ed5B7704C29827;
        h[3] = 0xB9Bb02813C802fFf656361fC10F3255706bc4C17;
        h[4] = 0xD758e17c0d96a6C753995D86e891E07286858130;
    }
}

contract RecoveryMigration_Base_Fork_Test is RecoveryMigration_Fork_Test {
    function _fork() internal override {
        vm.createSelectFork("base");
    }

    function _config() internal pure override returns (address, address, address) {
        return (
            0xB22f5eDbc62adCC093307025B8fdf75a0aa00e24,
            0xcbda8d83a5BC4fBf2bf939CaB3Cdb11dB8D31c52,
            0xC5201FFE258a95Af986E7cD1fcaD54f3f63f2C95
        );
    }

    function _holders() internal pure override returns (address[] memory h) {
        h = new address[](3);
        h[0] = 0x2F14549FBa71b8C86e2F226589c0D917bd967D73;
        h[1] = 0x87aCAc58a3d3966be2B8238BD000576C8b3CAE0C;
        h[2] = 0xd04Fcfa304546CA8F24fe9610D7240eDc3409Ce3;
    }
}
