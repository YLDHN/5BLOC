// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {PaddockMercato} from "../contracts/PaddockMercato.sol";
import {PaddockMercatoBase} from "./PaddockMercatoBase.sol";

/// Acteur pilote par le moteur aleatoire : il enchaine des operations au hasard entre 4 joueurs
/// et note ce qu'il observe (variables fantomes) pour que les invariants le verifient.
/// La graine est fixee par FUZZ_SEED (voir hardhat.config.ts) et affichee par scripts/fuzz-seeds.sh.
contract MercatoHandler is Test {
    PaddockMercato public pm;
    address[4] public players;

    uint256 public recruited;
    uint256 public merges;
    uint256 public trades;
    bool public lockViolated;
    bool public cooldownViolated;
    bool public historyViolated;
    bool public directTransferSucceeded;

    mapping(address => uint256) public lastMoveAt;
    mapping(address => bool) public hasMoved;
    uint256[] public openOffers;

    constructor(PaddockMercato pm_, address[4] memory players_) {
        pm = pm_;
        players = players_;
    }

    function _player(uint256 seed) internal view returns (address) {
        return players[seed % 4];
    }

    function _recordMove(address p) internal {
        if (hasMoved[p] && block.timestamp < lastMoveAt[p] + pm.COOLDOWN()) cooldownViolated = true;
        hasMoved[p] = true;
        lastMoveAt[p] = block.timestamp;
    }

    function _pickRider(address p, uint256 seed) internal view returns (uint256 id, bool ok) {
        uint256 n = pm.balanceOf(p);
        if (n == 0) return (0, false);
        return (pm.tokenOfOwnerByIndex(p, seed % n), true);
    }

    function warp(uint256 secs) external {
        vm.warp(block.timestamp + bound(secs, 1, 900));
    }

    /// Une fois sur deux, le joueur attend la fin de son cooldown (joueur patient) : sans cela,
    /// les sequences aleatoires atteignent rarement une ecurie pleine.
    function _maybeWaitCooldown(address p, uint256 seed) internal {
        if ((seed >> 8) % 2 == 0) {
            uint64 ready = pm.readyAt(p);
            if (block.timestamp < ready) vm.warp(ready);
        }
    }

    function recruit(uint256 seed) external {
        address p = _player(seed);
        _maybeWaitCooldown(p, seed);
        vm.prank(p);
        try pm.recruit() {
            recruited++;
            _recordMove(p);
        } catch {}
    }

    function propose(uint256 seedA, uint256 seedB, uint256 seedR1, uint256 seedR2) external {
        address a = _player(seedA);
        address b = _player(seedB);
        (uint256 offered, bool okA) = _pickRider(a, seedR1);
        (uint256 wanted, bool okB) = _pickRider(b, seedR2);
        if (!okA || !okB) return;
        vm.prank(a);
        try pm.proposeTrade(offered, wanted) returns (uint256 offerId) {
            openOffers.push(offerId);
        } catch {}
    }

    function accept(uint256 seed) external {
        if (openOffers.length == 0) return;
        uint256 offerId = openOffers[seed % openOffers.length];
        PaddockMercato.Offer memory o = pm.offer(offerId);
        if (o.status != PaddockMercato.OfferStatus.Open) return;
        uint256 offered = o.offeredTokenId;
        uint256 wanted = o.wantedTokenId;
        // Etat avant : lock et longueur de l'historique.
        uint64 lockA = pm.rider(offered).lockedUntil;
        uint64 lockB = pm.rider(wanted).lockedUntil;
        uint256 histA = pm.previousOwnersOf(offered).length;
        uint256 histB = pm.previousOwnersOf(wanted).length;
        vm.prank(o.recipient);
        try pm.acceptTrade(offerId) {
            trades++;
            if (block.timestamp < lockA || block.timestamp < lockB) lockViolated = true;
            if (pm.previousOwnersOf(offered).length != histA + 1) historyViolated = true;
            if (pm.previousOwnersOf(wanted).length != histB + 1) historyViolated = true;
            _recordMove(o.recipient);
            _recordMove(o.proposer);
        } catch {}
    }

    function merge(uint256 seed, uint256 seedA, uint256 seedB) external {
        address p = _player(seed);
        (uint256 a, bool okA) = _pickRider(p, seedA);
        (uint256 b, bool okB) = _pickRider(p, seedB);
        if (!okA || !okB) return;
        _maybeWaitCooldown(p, seed);
        uint64 lockA = pm.rider(a).lockedUntil;
        uint64 lockB = pm.rider(b).lockedUntil;
        vm.prank(p);
        try pm.merge(a, b) {
            merges++;
            if (block.timestamp < lockA || block.timestamp < lockB) lockViolated = true;
            _recordMove(p);
        } catch {}
    }

    function directTransfer(uint256 seed, uint256 seedTo, uint256 seedR) external {
        address p = _player(seed);
        (uint256 id, bool ok) = _pickRider(p, seedR);
        if (!ok) return;
        vm.prank(p);
        try pm.transferFrom(p, _player(seedTo), id) {
            directTransferSucceeded = true;
        } catch {}
    }
}

/// Invariants : proprietes qui doivent rester vraies apres n'importe quelle sequence d'operations.
contract PaddockMercatoInvariants is PaddockMercatoBase {
    MercatoHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new MercatoHandler(pm, [alice, bob, carol, makeAddr("dave")]);
        targetContract(address(handler));
    }

    /// R2 : jamais plus de MAX_RIDERS pilotes par ecurie.
    function invariant_rosterNeverExceedsLimit() public view {
        for (uint256 i = 0; i < 4; i++) {
            assertLe(pm.balanceOf(handler.players(i)), MAX);
        }
    }

    /// Fusion 2 -> 1 : pilotes vivants = recrutes - fusions.
    function invariant_supplyMatchesRecruitsMinusMerges() public view {
        assertEq(pm.totalSupply(), handler.recruited() - handler.merges());
    }

    /// R4 : aucun pilote verrouille n'a bouge.
    function invariant_lockedRiderNeverMoved() public view {
        assertFalse(handler.lockViolated());
    }

    /// R3 : deux operations d'un meme joueur sont separees d'au moins COOLDOWN.
    function invariant_cooldownRespected() public view {
        assertFalse(handler.cooldownViolated());
    }

    /// previousOwners croit d'exactement 1 a chaque changement d'ecurie.
    function invariant_historyGrowsByOnePerTransfer() public view {
        assertFalse(handler.historyViolated());
    }

    /// R8 : aucune cession directe n'a jamais reussi.
    function invariant_directTransferNeverSucceeds() public view {
        assertFalse(handler.directTransferSucceeded());
    }

    /// Le score d'une ecurie vide est nul ; sinon il couvre au moins la somme des cotes.
    function invariant_teamScoreCoversValues() public view {
        for (uint256 i = 0; i < 4; i++) {
            address p = handler.players(i);
            uint256[] memory ids = pm.ridersOf(p);
            uint256 values;
            for (uint256 j = 0; j < ids.length; j++) {
                values += pm.rider(ids[j]).value;
            }
            if (ids.length == 0) assertEq(pm.teamScore(p), 0);
            else assertGe(pm.teamScore(p), values);
        }
    }
}

/// Tests aleatoires sur une fonction (fuzz) : entrees tirees au hasard par le moteur.
contract PaddockMercatoFuzz is PaddockMercatoBase {
    /// Quel que soit le delai ecoule, le recrutement passe si et seulement si delai >= COOLDOWN.
    function testFuzz_cooldownBoundary(uint256 elapsed) public {
        elapsed = bound(elapsed, 0, 3 * COOLDOWN);
        vm.prank(alice);
        pm.recruit();
        vm.warp(T0 + elapsed);
        vm.prank(alice);
        if (elapsed < COOLDOWN) {
            vm.expectRevert(abi.encodeWithSelector(PaddockMercato.CooldownActive.selector, alice, uint64(T0 + COOLDOWN)));
            pm.recruit();
        } else {
            pm.recruit();
            assertEq(pm.balanceOf(alice), 2);
        }
    }

    /// Quel que soit le delai, un pilote ne peut etre propose que si delai >= LOCK.
    function testFuzz_lockBoundary(uint256 elapsed) public {
        elapsed = bound(elapsed, 0, 3 * LOCK);
        vm.prank(bob);
        uint256 b = pm.recruit();
        vm.prank(alice);
        uint256 a = pm.recruit();
        vm.warp(T0 + elapsed);
        vm.prank(alice);
        if (elapsed < LOCK) {
            vm.expectRevert(abi.encodeWithSelector(PaddockMercato.RiderLocked.selector, a, uint64(T0 + LOCK)));
            pm.proposeTrade(a, b);
        } else {
            pm.proposeTrade(a, b);
        }
    }

    /// Statistiques quelconques : une fiche est acceptee si et seulement si chaque stat <= 100.
    function testFuzz_catalogueStatBounds(uint8 s, uint8 b, uint8 c) public {
        PaddockMercato.CatalogueEntry memory e = _entry("Fuzz", s, b, c);
        vm.prank(owner);
        if (s > 100 || b > 100 || c > 100) {
            vm.expectRevert(PaddockMercato.InvalidEntry.selector);
            pm.addCatalogueEntry(PaddockMercato.Tier.Espoir, e);
        } else {
            uint256 id = pm.addCatalogueEntry(PaddockMercato.Tier.Espoir, e);
            assertEq(pm.catalogueEntry(id).speed, s);
        }
    }

    /// Score : formule verifiee contre un calcul independant, pour des stats quelconques.
    function testFuzz_teamScoreFormula(uint8 s1, uint8 b1, uint8 c1, uint8 s2, uint8 b2, uint8 c2) public {
        s1 = uint8(bound(s1, 0, 100));
        b1 = uint8(bound(b1, 0, 100));
        c1 = uint8(bound(c1, 0, 100));
        s2 = uint8(bound(s2, 0, 100));
        b2 = uint8(bound(b2, 0, 100));
        c2 = uint8(bound(c2, 0, 100));
        PaddockMercato fresh = new PaddockMercato(MAX, COOLDOWN, LOCK);
        fresh.addCatalogueEntry(PaddockMercato.Tier.Espoir, _entry("A", s1, b1, c1));
        fresh.addCatalogueEntry(PaddockMercato.Tier.Espoir, _entry("B", s2, b2, c2));
        vm.prank(alice);
        fresh.recruit();
        vm.warp(block.timestamp + COOLDOWN);
        vm.prank(alice);
        fresh.recruit();
        uint256 expected = 200 + 5 * (_max(s1, s2) + _max(b1, b2) + _max(c1, c2));
        assertEq(fresh.teamScore(alice), expected);
    }

    /// Ecart de niveau : un echange est accepte a la proposition si et seulement si l'ecart <= 1.
    function testFuzz_tierGapRule(uint8 tierA, uint8 tierB) public {
        tierA = uint8(bound(tierA, 0, 3));
        tierB = uint8(bound(tierB, 0, 3));
        uint256 a = _riderOfTier(alice, tierA);
        uint256 b = _riderOfTier(bob, tierB);
        uint256 gap = tierA > tierB ? tierA - tierB : tierB - tierA;
        vm.prank(alice);
        if (gap > 1) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    PaddockMercato.TierGapTooLarge.selector, PaddockMercato.Tier(tierA), PaddockMercato.Tier(tierB)
                )
            );
            pm.proposeTrade(a, b);
        } else {
            pm.proposeTrade(a, b);
        }
    }

    function _max(uint8 x, uint8 y) internal pure returns (uint256) {
        return x > y ? x : y;
    }

    /// Fabrique un pilote du niveau voulu par fusions successives (2^tier recrutements).
    function _riderOfTier(address p, uint8 tier) internal returns (uint256 id) {
        id = _recruitReady(p);
        for (uint8 t = 0; t < tier; t++) {
            uint256 other = _riderOfTier(p, t);
            vm.prank(p);
            id = pm.merge(id, other);
            _wait(LOCK);
        }
    }
}
