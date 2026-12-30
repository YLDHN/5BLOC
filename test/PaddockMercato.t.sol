// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {IERC721Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {PaddockMercato} from "../contracts/PaddockMercato.sol";
import {PaddockMercatoBase} from "./PaddockMercatoBase.sol";

/// Tests unitaires : chaque fonction publique, cas nominal et cas d'echec.
/// Les numeros CAx renvoient aux criteres d'acceptation de la fiche.
contract PaddockMercatoTest is PaddockMercatoBase {
    event MetadataUpdate(uint256 _tokenId);

    // ------------------------------------------------------------------ deploiement

    function test_constructor_setsParameters() public view {
        assertEq(pm.MAX_RIDERS(), MAX);
        assertEq(pm.COOLDOWN(), COOLDOWN);
        assertEq(pm.LOCK(), LOCK);
        assertEq(pm.owner(), owner);
        assertEq(pm.name(), "Paddock Mercato");
        assertEq(pm.symbol(), "PDK");
    }

    function test_constructor_revertsOnZeroMaxRiders() public {
        vm.expectRevert(PaddockMercato.InvalidConfig.selector);
        new PaddockMercato(0, COOLDOWN, LOCK);
    }

    function test_constructor_revertsOnMaxRidersBelowTwo() public {
        // Avec 1 seul pilote, la fusion (2 pilotes) serait impossible.
        vm.expectRevert(PaddockMercato.InvalidConfig.selector);
        new PaddockMercato(1, COOLDOWN, LOCK);
    }

    // ------------------------------------------------------------------ catalogue (CA8)

    function test_addCatalogueEntry_storesEntryAndCounts() public view {
        assertEq(pm.catalogueSize(PaddockMercato.Tier.Espoir), 3);
        assertEq(pm.catalogueSize(PaddockMercato.Tier.Pro), 2);
        assertEq(pm.catalogueSize(PaddockMercato.Tier.Champion), 2);
        assertEq(pm.catalogueSize(PaddockMercato.Tier.Legende), 1);
        PaddockMercato.CatalogueEntry memory e = pm.catalogueEntry(0);
        assertEq(e.name, "Theo Brandt");
        assertEq(e.documentCID, "bafydoc-Theo Brandt");
        assertEq(e.speed, 62);
    }

    function test_addCatalogueEntry_emitsEvent() public {
        vm.expectEmit(true, true, false, true);
        emit PaddockMercato.CatalogueEntryAdded(8, PaddockMercato.Tier.Pro, "Ada Kerr");
        vm.prank(owner);
        pm.addCatalogueEntry(PaddockMercato.Tier.Pro, _entry("Ada Kerr", 1, 2, 3));
    }

    function test_addCatalogueEntry_revertsForNonOwner() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        pm.addCatalogueEntry(PaddockMercato.Tier.Espoir, _entry("Pirate", 1, 1, 1));
    }

    function test_addCatalogueEntry_revertsOnEmptyName() public {
        vm.expectRevert(PaddockMercato.InvalidEntry.selector);
        vm.prank(owner);
        pm.addCatalogueEntry(PaddockMercato.Tier.Espoir, _entry("", 1, 1, 1));
    }

    function test_addCatalogueEntry_revertsOnStatAbove100() public {
        PaddockMercato.CatalogueEntry memory e = _entry("Trop fort", 101, 50, 50);
        vm.expectRevert(PaddockMercato.InvalidEntry.selector);
        vm.prank(owner);
        pm.addCatalogueEntry(PaddockMercato.Tier.Espoir, e);
        e.speed = 50;
        e.braking = 101;
        vm.expectRevert(PaddockMercato.InvalidEntry.selector);
        vm.prank(owner);
        pm.addCatalogueEntry(PaddockMercato.Tier.Espoir, e);
        e.braking = 50;
        e.consistency = 101;
        vm.expectRevert(PaddockMercato.InvalidEntry.selector);
        vm.prank(owner);
        pm.addCatalogueEntry(PaddockMercato.Tier.Espoir, e);
    }

    function test_addCatalogueEntry_revertsOnMissingCID() public {
        PaddockMercato.CatalogueEntry memory e = _entry("Sans image", 1, 1, 1);
        e.imageCID = "";
        vm.expectRevert(PaddockMercato.InvalidEntry.selector);
        vm.prank(owner);
        pm.addCatalogueEntry(PaddockMercato.Tier.Espoir, e);
        e = _entry("Sans document", 1, 1, 1);
        e.documentCID = "";
        vm.expectRevert(PaddockMercato.InvalidEntry.selector);
        vm.prank(owner);
        pm.addCatalogueEntry(PaddockMercato.Tier.Espoir, e);
        e = _entry("Sans fiche", 1, 1, 1);
        e.metadataCID = "";
        vm.expectRevert(PaddockMercato.InvalidEntry.selector);
        vm.prank(owner);
        pm.addCatalogueEntry(PaddockMercato.Tier.Espoir, e);
    }

    function test_catalogueEntry_revertsForUnknownId() public {
        vm.expectRevert(PaddockMercato.InvalidEntry.selector);
        pm.catalogueEntry(99);
    }

    // ------------------------------------------------------------------ recrutement

    function test_recruit_mintsEspoirWithMetadata() public {
        vm.expectEmit(true, true, false, true);
        emit PaddockMercato.Recruited(alice, 1, 0);
        vm.prank(alice);
        uint256 id = pm.recruit();
        assertEq(id, 1);
        assertEq(pm.ownerOf(id), alice);
        PaddockMercato.Rider memory r = pm.rider(id);
        assertEq(uint8(r.tier), uint8(PaddockMercato.Tier.Espoir));
        assertEq(r.value, 100);
        assertEq(r.entryId, 0);
        assertEq(r.createdAt, T0);
        assertEq(r.lastTransferAt, T0);
        assertEq(r.lockedUntil, T0 + LOCK);
        assertEq(r.mergedFrom[0], 0);
        assertEq(pm.previousOwnersOf(id).length, 0);
        assertEq(pm.readyAt(alice), T0 + COOLDOWN);
    }

    function test_recruit_distributesCatalogueInOrderThenWraps() public {
        _recruitReady(alice);
        _recruitReady(alice);
        _recruitReady(alice);
        uint256 fourth = _recruitReady(alice);
        assertEq(pm.rider(1).entryId, 0);
        assertEq(pm.rider(2).entryId, 1);
        assertEq(pm.rider(3).entryId, 2);
        assertEq(pm.rider(fourth).entryId, 0, "le catalogue repart au debut");
    }

    function test_recruit_revertsWhenRosterFull_CA1() public {
        for (uint256 i = 0; i < MAX; i++) {
            _recruitReady(alice);
        }
        assertEq(pm.balanceOf(alice), MAX);
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.RosterFull.selector, alice));
        vm.prank(alice);
        pm.recruit();
    }

    function test_recruit_cooldownBoundary_CA2() public {
        vm.prank(alice);
        pm.recruit();
        vm.warp(T0 + COOLDOWN - 1);
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.CooldownActive.selector, alice, uint64(T0 + COOLDOWN)));
        vm.prank(alice);
        pm.recruit();
        vm.warp(T0 + COOLDOWN);
        vm.prank(alice);
        pm.recruit();
        assertEq(pm.balanceOf(alice), 2);
    }

    function test_recruit_cooldownIsPerPlayer() public {
        vm.prank(alice);
        pm.recruit();
        vm.prank(bob);
        pm.recruit();
        assertEq(pm.balanceOf(bob), 1);
    }

    function test_recruit_revertsWhenCatalogueEmpty() public {
        PaddockMercato empty = new PaddockMercato(MAX, COOLDOWN, LOCK);
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.CatalogueEmpty.selector, PaddockMercato.Tier.Espoir));
        vm.prank(alice);
        empty.recruit();
    }

    function test_recruit_revertsWhenPaused() public {
        vm.prank(owner);
        pm.pause();
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(alice);
        pm.recruit();
    }

    function test_readyAt_isZeroBeforeAnyAction() public view {
        assertEq(pm.readyAt(alice), 0);
    }

    // ------------------------------------------------------------------ lock (CA3)

    function test_lock_blocksProposalUntilBoundary_CA3() public {
        uint256 a = _recruitReady(bob); // pilote de bob, deverrouille
        vm.warp(T0 + 10_000);
        vm.prank(alice);
        uint256 mine = pm.recruit();
        uint64 until = uint64(T0 + 10_000 + LOCK);
        vm.warp(until - 1);
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.RiderLocked.selector, mine, until));
        vm.prank(alice);
        pm.proposeTrade(mine, a);
        vm.warp(until);
        vm.prank(alice);
        pm.proposeTrade(mine, a);
    }

    function test_lock_blocksMergeOfLockedRider() public {
        uint256 a = _recruitReady(alice);
        vm.prank(alice);
        uint256 b = pm.recruit();
        _wait(COOLDOWN); // cooldown fini, lock de b toujours actif
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.RiderLocked.selector, b, pm.rider(b).lockedUntil));
        vm.prank(alice);
        pm.merge(a, b);
    }

    function test_lock_blocksAcceptWhenWantedRiderIsLocked() public {
        uint256 a = _recruitReady(alice);
        vm.prank(bob);
        uint256 b = pm.recruit(); // verrouille : peut etre vise, pas encore echange
        uint256 offerId = _propose(alice, a, b);
        _wait(COOLDOWN);
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.RiderLocked.selector, b, pm.rider(b).lockedUntil));
        vm.prank(bob);
        pm.acceptTrade(offerId);
        _wait(LOCK);
        vm.prank(bob);
        pm.acceptTrade(offerId);
        assertEq(pm.ownerOf(a), bob);
    }

    // ------------------------------------------------------------------ proposer un echange

    function test_proposeTrade_storesOfferAndEmits() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        vm.expectEmit(true, true, true, true);
        emit PaddockMercato.TradeProposed(1, alice, bob, a, b, uint64(block.timestamp + 24 hours));
        uint256 offerId = _propose(alice, a, b);
        assertEq(offerId, 1);
        PaddockMercato.Offer memory o = pm.offer(offerId);
        assertEq(o.proposer, alice);
        assertEq(o.recipient, bob);
        assertEq(o.offeredTokenId, a);
        assertEq(o.wantedTokenId, b);
        assertEq(o.createdAt, block.timestamp);
        assertEq(o.expiresAt, block.timestamp + 24 hours);
        assertEq(uint8(o.status), uint8(PaddockMercato.OfferStatus.Open));
    }

    function test_proposeTrade_doesNotStartCooldown() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        _wait(COOLDOWN);
        uint64 before = pm.readyAt(alice);
        _propose(alice, a, b);
        assertEq(pm.readyAt(alice), before);
    }

    function test_proposeTrade_revertsWhenNotOwner() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.NotRiderOwner.selector, a));
        vm.prank(carol);
        pm.proposeTrade(a, b);
    }

    function test_proposeTrade_revertsOnSelfTrade() public {
        uint256 a = _recruitReady(alice);
        uint256 a2 = _recruitReady(alice);
        vm.expectRevert(PaddockMercato.SelfTrade.selector);
        vm.prank(alice);
        pm.proposeTrade(a, a2);
    }

    function test_proposeTrade_revertsOnUnknownWantedRider() public {
        uint256 a = _recruitReady(alice);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, 999));
        vm.prank(alice);
        pm.proposeTrade(a, 999);
    }

    function test_proposeTrade_revertsWhenPaused() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        vm.prank(owner);
        pm.pause();
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(alice);
        pm.proposeTrade(a, b);
    }

    function test_proposeTrade_acceptsGapOfOneTier_CA5() public {
        uint256 pro = _makePro(alice);
        uint256 espoir = _recruitReady(bob);
        _propose(alice, pro, espoir);
        _propose(bob, espoir, pro);
    }

    function test_proposeTrade_revertsOnGapOfTwoTiers_CA5() public {
        uint256 champion = _makeChampion(alice);
        uint256 espoir = _recruitReady(bob);
        vm.expectRevert(
            abi.encodeWithSelector(
                PaddockMercato.TierGapTooLarge.selector, PaddockMercato.Tier.Espoir, PaddockMercato.Tier.Champion
            )
        );
        vm.prank(bob);
        pm.proposeTrade(espoir, champion);
        vm.expectRevert(
            abi.encodeWithSelector(
                PaddockMercato.TierGapTooLarge.selector, PaddockMercato.Tier.Champion, PaddockMercato.Tier.Espoir
            )
        );
        vm.prank(alice);
        pm.proposeTrade(champion, espoir);
    }

    // ------------------------------------------------------------------ accepter un echange

    function test_acceptTrade_swapsAtomically_CA4() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        _wait(COOLDOWN);
        uint256 offerId = _propose(alice, a, b);
        uint256 t = block.timestamp + 5;
        vm.warp(t);
        vm.expectEmit(true, true, true, true);
        emit PaddockMercato.TradeExecuted(offerId, alice, bob, a, b);
        vm.prank(bob);
        pm.acceptTrade(offerId);

        assertEq(pm.ownerOf(a), bob);
        assertEq(pm.ownerOf(b), alice);
        assertEq(pm.previousOwnersOf(a).length, 1);
        assertEq(pm.previousOwnersOf(a)[0], alice);
        assertEq(pm.previousOwnersOf(b)[0], bob);
        assertEq(pm.rider(a).lastTransferAt, t);
        assertEq(pm.rider(b).lastTransferAt, t);
        assertEq(pm.rider(a).lockedUntil, t + LOCK);
        assertEq(pm.rider(b).lockedUntil, t + LOCK);
        assertEq(pm.readyAt(alice), t + COOLDOWN, "cooldown du proposant relance");
        assertEq(pm.readyAt(bob), t + COOLDOWN, "cooldown du destinataire relance");
        assertEq(uint8(pm.offer(offerId).status), uint8(PaddockMercato.OfferStatus.Executed));
    }

    function test_acceptTrade_emitsMetadataUpdateForBothRiders() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        _wait(COOLDOWN);
        uint256 offerId = _propose(alice, a, b);
        vm.expectEmit(false, false, false, true);
        emit MetadataUpdate(a);
        vm.expectEmit(false, false, false, true);
        emit MetadataUpdate(b);
        vm.prank(bob);
        pm.acceptTrade(offerId);
    }

    function test_acceptTrade_betweenTwoFullRosters_CA4bis() public {
        for (uint256 i = 0; i < MAX; i++) {
            _recruitReady(alice);
            _recruitReady(bob);
        }
        uint256 a = pm.ridersOf(alice)[0];
        uint256 b = pm.ridersOf(bob)[0];
        _wait(COOLDOWN);
        uint256 offerId = _propose(alice, a, b);
        vm.prank(bob);
        pm.acceptTrade(offerId);
        assertEq(pm.balanceOf(alice), MAX);
        assertEq(pm.balanceOf(bob), MAX);
        assertEq(pm.ownerOf(a), bob);
    }

    function test_acceptTrade_checksCounterpartyCooldown_CA2bis() public {
        uint256 b = _recruitReady(bob);
        uint256 a = _recruitReady(alice);
        uint256 offerId = _propose(alice, a, b);
        // alice agit (recrute) juste avant que bob accepte
        uint256 t = block.timestamp;
        vm.prank(alice);
        pm.recruit();
        vm.warp(t + COOLDOWN - 1);
        vm.expectRevert(
            abi.encodeWithSelector(PaddockMercato.CounterpartyCooldown.selector, alice, uint64(t + COOLDOWN))
        );
        vm.prank(bob);
        pm.acceptTrade(offerId);
        vm.warp(t + COOLDOWN);
        vm.prank(bob);
        pm.acceptTrade(offerId);
        assertEq(pm.ownerOf(a), bob);
    }

    function test_acceptTrade_checksOwnCooldown() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        uint256 offerId = _propose(alice, a, b);
        uint256 t = block.timestamp;
        vm.prank(bob);
        pm.recruit();
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.CooldownActive.selector, bob, uint64(t + COOLDOWN)));
        vm.prank(bob);
        pm.acceptTrade(offerId);
    }

    function test_acceptTrade_revertsWhenNotRecipient() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        uint256 offerId = _propose(alice, a, b);
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.NotRecipient.selector, offerId));
        vm.prank(carol);
        pm.acceptTrade(offerId);
    }

    function test_acceptTrade_staleWhenWantedRiderChangedHands_CA12() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        uint256 c = _recruitReady(carol);
        uint256 offerFromAlice = _propose(alice, a, b); // vise b chez bob
        // b part chez carol par un autre echange
        uint256 offerFromCarol = _propose(carol, c, b);
        vm.prank(bob);
        pm.acceptTrade(offerFromCarol);
        _wait(LOCK);
        // ni l'ancien proprietaire...
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.OfferStale.selector, offerFromAlice));
        vm.prank(bob);
        pm.acceptTrade(offerFromAlice);
        // ... ni le nouveau ne peuvent accepter
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.NotRecipient.selector, offerFromAlice));
        vm.prank(carol);
        pm.acceptTrade(offerFromAlice);
    }

    function test_acceptTrade_staleWhenRiderLeftAndCameBack_CA12() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        uint256 c = _recruitReady(carol);
        uint256 oldOffer = _propose(alice, a, b);
        // b part chez carol puis revient chez bob
        uint256 o1 = _propose(carol, c, b);
        vm.prank(bob);
        pm.acceptTrade(o1);
        _wait(LOCK);
        uint256 o2 = _propose(carol, b, c);
        vm.prank(bob);
        pm.acceptTrade(o2);
        _wait(LOCK);
        assertEq(pm.ownerOf(b), bob);
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.OfferStale.selector, oldOffer));
        vm.prank(bob);
        pm.acceptTrade(oldOffer);
    }

    function test_acceptTrade_staleWhenOfferedRiderWasMerged() public {
        uint256 a = _recruitReady(alice);
        uint256 a2 = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        uint256 offerId = _propose(alice, a, b);
        vm.prank(alice);
        pm.merge(a, a2);
        _wait(COOLDOWN);
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.OfferStale.selector, offerId));
        vm.prank(bob);
        pm.acceptTrade(offerId);
    }

    function test_acceptTrade_secondOfferOnSameRiderFails() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        uint256 c = _recruitReady(carol);
        uint256 fromAlice = _propose(alice, a, b);
        uint256 fromCarol = _propose(carol, c, b);
        vm.prank(bob);
        pm.acceptTrade(fromAlice);
        _wait(LOCK);
        // l'offre de carol reste adressee a bob, mais b est parti : offre caduque
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.OfferStale.selector, fromCarol));
        vm.prank(bob);
        pm.acceptTrade(fromCarol);
    }

    function test_acceptTrade_expiryBoundary() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        uint256 t = block.timestamp;
        uint256 offerId = _propose(alice, a, b);
        vm.warp(t + 24 hours);
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.OfferExpired.selector, offerId));
        vm.prank(bob);
        pm.acceptTrade(offerId);
        vm.warp(t + 24 hours - 1);
        vm.prank(bob);
        pm.acceptTrade(offerId);
    }

    function test_acceptTrade_revertsWhenAlreadyExecuted() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        uint256 offerId = _propose(alice, a, b);
        vm.prank(bob);
        pm.acceptTrade(offerId);
        _wait(LOCK);
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.OfferNotOpen.selector, offerId));
        vm.prank(bob);
        pm.acceptTrade(offerId);
    }

    function test_acceptTrade_revertsForUnknownOffer() public {
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.OfferNotOpen.selector, 42));
        vm.prank(bob);
        pm.acceptTrade(42);
    }

    function test_acceptTrade_revertsWhenPaused() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        uint256 offerId = _propose(alice, a, b);
        vm.prank(owner);
        pm.pause();
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(bob);
        pm.acceptTrade(offerId);
    }

    // ------------------------------------------------------------------ annuler / refuser

    function test_cancelTrade_byProposer() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        uint256 offerId = _propose(alice, a, b);
        vm.expectEmit(true, false, false, false);
        emit PaddockMercato.TradeCancelled(offerId);
        vm.prank(alice);
        pm.cancelTrade(offerId);
        assertEq(uint8(pm.offer(offerId).status), uint8(PaddockMercato.OfferStatus.Cancelled));
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.OfferNotOpen.selector, offerId));
        vm.prank(bob);
        pm.acceptTrade(offerId);
    }

    function test_cancelTrade_revertsForOthers() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        uint256 offerId = _propose(alice, a, b);
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.NotProposer.selector, offerId));
        vm.prank(bob);
        pm.cancelTrade(offerId);
    }

    function test_cancelTrade_revertsWhenNotOpen() public {
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.OfferNotOpen.selector, 7));
        vm.prank(alice);
        pm.cancelTrade(7);
    }

    function test_rejectTrade_byRecipient() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        uint256 offerId = _propose(alice, a, b);
        vm.expectEmit(true, false, false, false);
        emit PaddockMercato.TradeRejected(offerId);
        vm.prank(bob);
        pm.rejectTrade(offerId);
        assertEq(uint8(pm.offer(offerId).status), uint8(PaddockMercato.OfferStatus.Rejected));
    }

    function test_rejectTrade_revertsForOthers() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        uint256 offerId = _propose(alice, a, b);
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.NotRecipient.selector, offerId));
        vm.prank(alice);
        pm.rejectTrade(offerId);
    }

    function test_rejectTrade_revertsWhenNotOpen() public {
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.OfferNotOpen.selector, 3));
        vm.prank(bob);
        pm.rejectTrade(3);
    }

    // ------------------------------------------------------------------ fusion (CA6, CA13)

    function test_merge_burnsTwoAndMintsNextTier_CA6() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(alice);
        vm.expectEmit(true, true, false, true);
        emit PaddockMercato.Promoted(alice, 3, a, b, PaddockMercato.Tier.Pro);
        vm.prank(alice);
        uint256 pro = pm.merge(a, b);
        assertEq(pm.balanceOf(alice), 1);
        assertEq(pm.ownerOf(pro), alice);
        PaddockMercato.Rider memory r = pm.rider(pro);
        assertEq(uint8(r.tier), uint8(PaddockMercato.Tier.Pro));
        assertEq(r.value, 350);
        assertEq(r.entryId, 3, "premiere fiche Pro du catalogue");
        assertEq(r.mergedFrom[0], a);
        assertEq(r.mergedFrom[1], b);
        assertEq(r.lockedUntil, block.timestamp + LOCK);
        assertEq(pm.readyAt(alice), block.timestamp + COOLDOWN);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, a));
        pm.ownerOf(a);
    }

    function test_merge_soloPlayerReachesLegendWithinRosterLimit_CA6() public {
        uint256 legend = _makeLegend(alice);
        assertEq(uint8(pm.rider(legend).tier), uint8(PaddockMercato.Tier.Legende));
        assertEq(pm.rider(legend).value, 4000);
        assertEq(pm.balanceOf(alice), 1);
        assertEq(pm.totalSupply(), 1);
    }

    function test_merge_revertsOnSameRider() public {
        uint256 a = _recruitReady(alice);
        vm.expectRevert(PaddockMercato.SameRider.selector);
        vm.prank(alice);
        pm.merge(a, a);
    }

    function test_merge_revertsWhenNotOwner() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(bob);
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.NotRiderOwner.selector, b));
        vm.prank(alice);
        pm.merge(a, b);
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.NotRiderOwner.selector, a));
        vm.prank(bob);
        pm.merge(a, b);
    }

    function test_merge_revertsOnTierMismatch() public {
        uint256 pro = _makePro(alice);
        uint256 espoir = _recruitReady(alice);
        vm.expectRevert(
            abi.encodeWithSelector(PaddockMercato.TierMismatch.selector, PaddockMercato.Tier.Pro, PaddockMercato.Tier.Espoir)
        );
        vm.prank(alice);
        pm.merge(pro, espoir);
    }

    function test_merge_revertsFromLegend() public {
        // Deux Legendes chez alice : elle garde une Legende, fabrique un Champion,
        // puis l'echange contre la Legende de bob (ecart d'un niveau autorise).
        uint256 l1 = _makeLegend(alice);
        uint256 champ = _makeChampion(alice);
        uint256 l2 = _makeLegend(bob);
        uint256 offerId = _propose(alice, champ, l2);
        vm.prank(bob);
        pm.acceptTrade(offerId);
        _wait(LOCK);
        assertEq(pm.ownerOf(l2), alice);
        vm.expectRevert(PaddockMercato.MaxTierReached.selector);
        vm.prank(alice);
        pm.merge(l1, l2);
    }

    function test_merge_revertsWhenNextTierCatalogueEmpty_CA13() public {
        PaddockMercato small = new PaddockMercato(MAX, COOLDOWN, LOCK);
        small.addCatalogueEntry(PaddockMercato.Tier.Espoir, _entry("Seul", 10, 10, 10));
        vm.prank(alice);
        uint256 a = small.recruit();
        _wait(LOCK);
        vm.prank(alice);
        uint256 b = small.recruit();
        _wait(LOCK);
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.CatalogueEmpty.selector, PaddockMercato.Tier.Pro));
        vm.prank(alice);
        small.merge(a, b);
    }

    function test_merge_checksCooldown() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(alice);
        uint256 t = block.timestamp;
        vm.prank(alice);
        pm.recruit(); // nouvelle action : le cooldown repart
        vm.warp(t + COOLDOWN - 1);
        vm.expectRevert(abi.encodeWithSelector(PaddockMercato.CooldownActive.selector, alice, uint64(t + COOLDOWN)));
        vm.prank(alice);
        pm.merge(a, b);
        vm.warp(t + COOLDOWN);
        vm.prank(alice);
        pm.merge(a, b);
    }

    function test_merge_revertsWhenPaused() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(alice);
        vm.prank(owner);
        pm.pause();
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(alice);
        pm.merge(a, b);
    }

    // ------------------------------------------------------------------ transferts directs (CA11)

    function test_transferFrom_isDisabled_CA11() public {
        uint256 a = _recruitReady(alice);
        vm.expectRevert(PaddockMercato.DirectTransferDisabled.selector);
        vm.prank(alice);
        pm.transferFrom(alice, bob, a);
    }

    function test_safeTransferFrom_isDisabled_CA11() public {
        uint256 a = _recruitReady(alice);
        vm.expectRevert(PaddockMercato.DirectTransferDisabled.selector);
        vm.prank(alice);
        pm.safeTransferFrom(alice, bob, a);
    }

    function test_safeTransferFromWithData_isDisabled_CA11() public {
        uint256 a = _recruitReady(alice);
        vm.expectRevert(PaddockMercato.DirectTransferDisabled.selector);
        vm.prank(alice);
        pm.safeTransferFrom(alice, bob, a, "x");
    }

    function test_transferFrom_isDisabledForApprovedOperator_CA11() public {
        uint256 a = _recruitReady(alice);
        vm.prank(alice);
        pm.setApprovalForAll(carol, true);
        vm.expectRevert(PaddockMercato.DirectTransferDisabled.selector);
        vm.prank(carol);
        pm.transferFrom(alice, carol, a);
    }

    function test_contract_rejectsEther() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(pm).call{value: 1 ether}("");
        assertFalse(ok);
        assertEq(address(pm).balance, 0);
    }

    // ------------------------------------------------------------------ pause (CA8)

    function test_pause_onlyOwner_CA8() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        pm.pause();
        vm.prank(owner);
        pm.pause();
        assertTrue(pm.paused());
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vm.prank(alice);
        pm.unpause();
        vm.prank(owner);
        pm.unpause();
        assertFalse(pm.paused());
        vm.prank(alice);
        pm.recruit();
    }

    function test_ownership_twoStepTransfer() public {
        vm.prank(owner);
        pm.transferOwnership(alice);
        assertEq(pm.owner(), owner, "le transfert attend l'acceptation");
        vm.prank(alice);
        pm.acceptOwnership();
        assertEq(pm.owner(), alice);
    }

    // ------------------------------------------------------------------ lectures

    function test_ridersOf_listsTokens() public {
        uint256 a = _recruitReady(alice);
        uint256 b = _recruitReady(alice);
        uint256[] memory ids = pm.ridersOf(alice);
        assertEq(ids.length, 2);
        assertEq(ids[0], a);
        assertEq(ids[1], b);
        assertEq(pm.ridersOf(bob).length, 0);
    }

    function test_rider_revertsForUnknownToken() public {
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, 5));
        pm.rider(5);
    }

    function test_tierValue_matchesRules() public view {
        assertEq(pm.tierValue(PaddockMercato.Tier.Espoir), 100);
        assertEq(pm.tierValue(PaddockMercato.Tier.Pro), 350);
        assertEq(pm.tierValue(PaddockMercato.Tier.Champion), 1200);
        assertEq(pm.tierValue(PaddockMercato.Tier.Legende), 4000);
    }

    function test_supportsInterfaces() public view {
        assertTrue(pm.supportsInterface(0x49064906), "EIP-4906");
        assertTrue(pm.supportsInterface(0x80ac58cd), "ERC-721");
        assertTrue(pm.supportsInterface(0x780e9d63), "ERC-721 Enumerable");
        assertTrue(pm.supportsInterface(0x5b5e139f), "ERC-721 Metadata");
        assertFalse(pm.supportsInterface(0xffffffff));
    }

    function test_staticURI_pointsToIpfsMetadata() public {
        uint256 a = _recruitReady(alice);
        assertEq(pm.staticURI(a), "ipfs://bafymeta-Theo Brandt");
    }

    function test_staticURI_revertsForUnknownToken() public {
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, 9));
        pm.staticURI(9);
    }

    function test_tokenURI_isBase64Json() public {
        uint256 a = _recruitReady(alice);
        string memory uri = pm.tokenURI(a);
        bytes memory prefix = bytes("data:application/json;base64,");
        bytes memory u = bytes(uri);
        assertGt(u.length, prefix.length);
        for (uint256 i = 0; i < prefix.length; i++) {
            assertEq(u[i], prefix[i]);
        }
    }

    function test_tokenURI_revertsForUnknownToken() public {
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721NonexistentToken.selector, 9));
        pm.tokenURI(9);
    }

    // ------------------------------------------------------------------ score (CA14)

    function test_teamScore_emptyRosterIsZero_CA14() public view {
        assertEq(pm.teamScore(alice), 0);
    }

    function test_teamScore_knownComposition_CA14() public {
        _recruitReady(alice); // Theo 62/55/70
        _recruitReady(alice); // Nico 58/66/61
        // cotes 200 + 5 * (62 + 66 + 70) = 200 + 990 = 1190
        assertEq(pm.teamScore(alice), 1190);
    }

    function test_teamScore_changesAfterSameTierTrade_CA14() public {
        uint256 theo = _recruitReady(alice); // 62/55/70
        _recruitReady(bob); // Nico 58/66/61
        uint256 lou = _recruitReady(bob); // Lou 50/72/64
        // alice : 100 + 5*(62+55+70) = 1035
        assertEq(pm.teamScore(alice), 1035);
        uint256 offerId = _propose(alice, theo, lou);
        vm.prank(bob);
        pm.acceptTrade(offerId);
        // alice a Lou : 100 + 5*(50+72+64) = 1030
        assertEq(pm.teamScore(alice), 1030);
        // bob a Nico + Theo : 200 + 5*(62+66+70) = 1190
        assertEq(pm.teamScore(bob), 1190);
    }

    // ------------------------------------------------------------------ aides

    function _makePro(address p) internal returns (uint256) {
        uint256 a = _recruitReady(p);
        uint256 b = _recruitReady(p);
        vm.prank(p);
        uint256 pro = pm.merge(a, b);
        _wait(LOCK);
        return pro;
    }

    function _makeChampion(address p) internal returns (uint256) {
        uint256 p1 = _makePro(p);
        uint256 p2 = _makePro(p);
        vm.prank(p);
        uint256 c = pm.merge(p1, p2);
        _wait(LOCK);
        return c;
    }

    function _makeLegend(address p) internal returns (uint256) {
        uint256 c1 = _makeChampion(p);
        uint256 c2 = _makeChampion(p);
        vm.prank(p);
        uint256 l = pm.merge(c1, c2);
        _wait(LOCK);
        return l;
    }
}
