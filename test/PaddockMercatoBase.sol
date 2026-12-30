// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {PaddockMercato} from "../contracts/PaddockMercato.sol";

/// Socle commun des tests : deploiement avec les valeurs de l'enonce et catalogue de depart.
abstract contract PaddockMercatoBase is Test {
    uint8 internal constant MAX = 4;
    uint64 internal constant COOLDOWN = 300; // 5 min
    uint64 internal constant LOCK = 600; // 10 min
    uint256 internal constant T0 = 1_766_300_000; // 2025-12-21, instant de depart fixe

    PaddockMercato internal pm;
    address internal owner = makeAddr("owner");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");

    function setUp() public virtual {
        vm.warp(T0);
        vm.prank(owner);
        pm = new PaddockMercato(MAX, COOLDOWN, LOCK);
        _seedCatalogue(pm);
    }

    function _entry(string memory name, uint8 s, uint8 b, uint8 c)
        internal
        pure
        returns (PaddockMercato.CatalogueEntry memory)
    {
        return PaddockMercato.CatalogueEntry({
            name: name,
            imageCID: string.concat("bafyimg-", name),
            documentCID: string.concat("bafydoc-", name),
            metadataCID: string.concat("bafymeta-", name),
            speed: s,
            braking: b,
            consistency: c
        });
    }

    /// 3 Espoirs, 2 Pros, 2 Champions, 1 Legende.
    function _seedCatalogue(PaddockMercato target) internal {
        vm.startPrank(owner);
        target.addCatalogueEntry(PaddockMercato.Tier.Espoir, _entry("Theo Brandt", 62, 55, 70));
        target.addCatalogueEntry(PaddockMercato.Tier.Espoir, _entry("Nico Varela", 58, 66, 61));
        target.addCatalogueEntry(PaddockMercato.Tier.Espoir, _entry("Lou Ferrand", 50, 72, 64));
        target.addCatalogueEntry(PaddockMercato.Tier.Pro, _entry("Iker Solano", 74, 71, 77));
        target.addCatalogueEntry(PaddockMercato.Tier.Pro, _entry("Sami Okoro", 80, 69, 70));
        target.addCatalogueEntry(PaddockMercato.Tier.Champion, _entry("Ruben Achterberg", 86, 84, 81));
        target.addCatalogueEntry(PaddockMercato.Tier.Champion, _entry("Elio Marchetti", 83, 88, 85));
        target.addCatalogueEntry(PaddockMercato.Tier.Legende, _entry("Kaito Mori", 95, 93, 96));
        vm.stopPrank();
    }

    function _wait(uint256 secs) internal {
        vm.warp(block.timestamp + secs);
    }

    /// Recrute pour `p` puis attend la fin du cooldown et du lock.
    function _recruitReady(address p) internal returns (uint256 id) {
        vm.prank(p);
        id = pm.recruit();
        _wait(LOCK);
    }

    function _propose(address p, uint256 offered, uint256 wanted) internal returns (uint256 offerId) {
        vm.prank(p);
        offerId = pm.proposeTrade(offered, wanted);
    }
}
