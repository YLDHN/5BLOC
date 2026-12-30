// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {ERC721Enumerable} from "@openzeppelin/contracts/token/ERC721/extensions/ERC721Enumerable.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {IERC4906} from "@openzeppelin/contracts/interfaces/IERC4906.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {Base64} from "@openzeppelin/contracts/utils/Base64.sol";

/// @title Paddock Mercato
/// @notice Jeu de mercato : chaque pilote moto (invente) est un token ERC-721 de niveau Espoir, Pro,
/// Champion ou Legende. Une ecurie aligne au plus MAX_RIDERS pilotes ; on recrute, on echange (un
/// contre un, ecart d'un niveau au plus) et on fusionne (2 pilotes -> 1 du niveau superieur).
/// Toutes les regles metier sont verifiees ici, jamais seulement dans l'interface.
/// @dev Repartition des controles :
///  - limite de possession (R2) : dans `recruit`, plus une verification a chaque creation dans `_update` ;
///    jamais sur un transfert interne (un echange un contre un ne change pas les soldes) ;
///  - cooldown (R3) : aux points d'entree `recruit`, `acceptTrade` (les deux joueurs) et `merge` ;
///  - lock (R4) : dans `_update`, pour tout pilote qui sort d'une ecurie (transfert ou destruction).
/// Le contrat ne fait aucun appel externe (`_mint`, `_transfer`) et ne recoit pas d'ETH.
contract PaddockMercato is ERC721Enumerable, Ownable2Step, Pausable, IERC4906 {
    using Strings for uint256;
    using Strings for address;

    // ------------------------------------------------------------------ types

    enum Tier { Espoir, Pro, Champion, Legende }
    enum OfferStatus { None, Open, Executed, Cancelled, Rejected }

    /// Fiche d'un pilote du catalogue. Les fichiers (image, document, fiche JSON) sont sur IPFS ;
    /// le contrat garde leurs CID et ce qu'il doit pouvoir lire lui-meme (nom, statistiques).
    struct CatalogueEntry {
        string name;
        string imageCID;
        string documentCID;
        string metadataCID;
        uint8 speed;
        uint8 braking;
        uint8 consistency;
    }

    /// Ce qui change au fil de la vie d'un pilote, garde dans le contrat (un fichier IPFS est immuable).
    struct Rider {
        Tier tier;
        uint32 value;
        uint32 entryId;
        uint64 createdAt;
        uint64 lastTransferAt;
        uint64 lockedUntil;
        uint256[2] mergedFrom;
    }

    struct Offer {
        address proposer;
        address recipient;
        uint256 offeredTokenId;
        uint256 wantedTokenId;
        uint64 createdAt;
        uint64 expiresAt;
        OfferStatus status;
    }

    // ------------------------------------------------------------------ erreurs

    error InvalidConfig();
    error InvalidEntry();
    error RosterFull(address player);
    error CooldownActive(address player, uint64 readyAt);
    error CounterpartyCooldown(address player, uint64 readyAt);
    error RiderLocked(uint256 tokenId, uint64 lockedUntil);
    error CatalogueEmpty(Tier tier);
    error NotRiderOwner(uint256 tokenId);
    error SelfTrade();
    error TierGapTooLarge(Tier offered, Tier wanted);
    error OfferNotOpen(uint256 offerId);
    error OfferExpired(uint256 offerId);
    error OfferStale(uint256 offerId);
    error NotRecipient(uint256 offerId);
    error NotProposer(uint256 offerId);
    error SameRider();
    error TierMismatch(Tier a, Tier b);
    error MaxTierReached();
    error DirectTransferDisabled();

    // ------------------------------------------------------------------ evenements

    event CatalogueEntryAdded(uint256 indexed entryId, Tier indexed tier, string name);
    event Recruited(address indexed player, uint256 indexed tokenId, uint256 entryId);
    event TradeProposed(
        uint256 indexed offerId,
        address indexed proposer,
        address indexed recipient,
        uint256 offeredTokenId,
        uint256 wantedTokenId,
        uint64 expiresAt
    );
    event TradeCancelled(uint256 indexed offerId);
    event TradeRejected(uint256 indexed offerId);
    event TradeExecuted(
        uint256 indexed offerId,
        address indexed proposer,
        address indexed recipient,
        uint256 offeredTokenId,
        uint256 wantedTokenId
    );
    event Promoted(address indexed player, uint256 indexed newTokenId, uint256 burnedA, uint256 burnedB, Tier newTier);

    // ------------------------------------------------------------------ parametres

    /// Duree de validite d'une offre d'echange.
    uint64 public constant OFFER_TTL = 24 hours;
    /// Poids du bonus de complementarite dans le score d'ecurie.
    uint256 public constant BONUS_FACTOR = 5;

    /// Nombre maximal de pilotes par ecurie (adresse).
    uint8 public immutable MAX_RIDERS;
    /// Delai minimal (s) entre deux operations qui deplacent des pilotes, pour un meme joueur.
    uint64 public immutable COOLDOWN;
    /// Duree (s) pendant laquelle un pilote qui vient d'arriver ne peut pas repartir.
    uint64 public immutable LOCK;

    // ------------------------------------------------------------------ etat

    CatalogueEntry[] private _entries;
    mapping(Tier => uint32[]) private _entriesByTier;
    mapping(Tier => uint256) private _nextEntryIndex;

    mapping(uint256 => Rider) private _riders;
    mapping(uint256 => address[]) private _previousOwners;
    mapping(address => uint64) private _lastActionAt;

    mapping(uint256 => Offer) private _offers;
    uint256 private _nextOfferId = 1;
    uint256 private _nextTokenId = 1;

    constructor(uint8 maxRiders_, uint64 cooldown_, uint64 lock_)
        ERC721("Paddock Mercato", "PDK")
        Ownable(msg.sender)
    {
        // Moins de 2 places rendrait la fusion (2 pilotes) impossible.
        if (maxRiders_ < 2) revert InvalidConfig();
        MAX_RIDERS = maxRiders_;
        COOLDOWN = cooldown_;
        LOCK = lock_;
    }

    // ------------------------------------------------------------------ administration

    /// Ajoute une fiche au catalogue d'un niveau. Une fiche n'est jamais modifiee ensuite.
    function addCatalogueEntry(Tier tier, CatalogueEntry calldata entry) external onlyOwner returns (uint256 entryId) {
        if (
            bytes(entry.name).length == 0 || bytes(entry.imageCID).length == 0
                || bytes(entry.documentCID).length == 0 || bytes(entry.metadataCID).length == 0
                || entry.speed > 100 || entry.braking > 100 || entry.consistency > 100
        ) revert InvalidEntry();
        entryId = _entries.length;
        _entries.push(entry);
        _entriesByTier[tier].push(uint32(entryId));
        emit CatalogueEntryAdded(entryId, tier, entry.name);
    }

    /// Suspend recrutement, offres, echanges et fusions (urgence). Ne deplace aucun pilote.
    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    // ------------------------------------------------------------------ jeu

    /// Recrute gratuitement un Espoir (fiches distribuees dans l'ordre du catalogue).
    function recruit() external whenNotPaused returns (uint256 tokenId) {
        _requireCooldown(msg.sender);
        if (balanceOf(msg.sender) >= MAX_RIDERS) revert RosterFull(msg.sender);
        uint32 entryId = _takeEntry(Tier.Espoir);
        _markAction(msg.sender);
        tokenId = _mintRider(msg.sender, Tier.Espoir, entryId, [uint256(0), uint256(0)]);
        emit Recruited(msg.sender, tokenId, entryId);
    }

    /// Propose d'echanger un de ses pilotes contre le pilote d'une autre ecurie.
    /// Ne deplace rien : pas de cooldown. Le pilote propose doit etre deverrouille.
    function proposeTrade(uint256 offeredTokenId, uint256 wantedTokenId)
        external
        whenNotPaused
        returns (uint256 offerId)
    {
        if (_ownerOf(offeredTokenId) != msg.sender) revert NotRiderOwner(offeredTokenId);
        address recipient = ownerOf(wantedTokenId);
        if (recipient == msg.sender) revert SelfTrade();
        _requireUnlocked(offeredTokenId);
        Tier offeredTier = _riders[offeredTokenId].tier;
        Tier wantedTier = _riders[wantedTokenId].tier;
        if (_tierGap(offeredTier, wantedTier) > 1) revert TierGapTooLarge(offeredTier, wantedTier);

        offerId = _nextOfferId++;
        uint64 nowTs = uint64(block.timestamp);
        uint64 expiresAt = nowTs + OFFER_TTL;
        _offers[offerId] = Offer({
            proposer: msg.sender,
            recipient: recipient,
            offeredTokenId: offeredTokenId,
            wantedTokenId: wantedTokenId,
            createdAt: nowTs,
            expiresAt: expiresAt,
            status: OfferStatus.Open
        });
        emit TradeProposed(offerId, msg.sender, recipient, offeredTokenId, wantedTokenId, expiresAt);
    }

    function cancelTrade(uint256 offerId) external {
        Offer storage o = _openOffer(offerId);
        if (o.proposer != msg.sender) revert NotProposer(offerId);
        o.status = OfferStatus.Cancelled;
        emit TradeCancelled(offerId);
    }

    function rejectTrade(uint256 offerId) external {
        Offer storage o = _openOffer(offerId);
        if (o.recipient != msg.sender) revert NotRecipient(offerId);
        o.status = OfferStatus.Rejected;
        emit TradeRejected(offerId);
    }

    /// Accepte une offre : les deux pilotes changent d'ecurie dans la meme transaction, ou aucun.
    function acceptTrade(uint256 offerId) external whenNotPaused {
        Offer storage o = _openOffer(offerId);
        if (block.timestamp >= o.expiresAt) revert OfferExpired(offerId);
        if (o.recipient != msg.sender) revert NotRecipient(offerId);

        address proposer = o.proposer;
        uint256 offered = o.offeredTokenId;
        uint256 wanted = o.wantedTokenId;
        // Offre caduque si un des deux pilotes a change d'ecurie (meme s'il est revenu) ou a disparu.
        if (
            _ownerOf(wanted) != msg.sender || _ownerOf(offered) != proposer
                || _riders[offered].lastTransferAt > o.createdAt || _riders[wanted].lastTransferAt > o.createdAt
        ) revert OfferStale(offerId);

        _requireCooldown(msg.sender);
        uint64 proposerReady = readyAt(proposer);
        if (block.timestamp < proposerReady) revert CounterpartyCooldown(proposer, proposerReady);

        o.status = OfferStatus.Executed;
        _markAction(msg.sender);
        _markAction(proposer);
        // Le lock des deux pilotes est verifie dans _update.
        _transfer(proposer, msg.sender, offered);
        _transfer(msg.sender, proposer, wanted);
        emit TradeExecuted(offerId, proposer, msg.sender, offered, wanted);
    }

    /// Fusionne 2 pilotes du meme niveau en 1 pilote du niveau superieur.
    function merge(uint256 tokenA, uint256 tokenB) external whenNotPaused returns (uint256 newTokenId) {
        if (tokenA == tokenB) revert SameRider();
        if (_ownerOf(tokenA) != msg.sender) revert NotRiderOwner(tokenA);
        if (_ownerOf(tokenB) != msg.sender) revert NotRiderOwner(tokenB);
        Tier tier = _riders[tokenA].tier;
        Tier tierB = _riders[tokenB].tier;
        if (tier != tierB) revert TierMismatch(tier, tierB);
        if (tier == Tier.Legende) revert MaxTierReached();
        _requireCooldown(msg.sender);

        Tier next = Tier(uint8(tier) + 1);
        uint32 entryId = _takeEntry(next);
        _markAction(msg.sender);
        // Detruire d'abord (le lock est verifie dans _update), creer ensuite.
        _burn(tokenA);
        _burn(tokenB);
        newTokenId = _mintRider(msg.sender, next, entryId, [tokenA, tokenB]);
        emit Promoted(msg.sender, newTokenId, tokenA, tokenB, next);
    }

    // ------------------------------------------------------------------ lectures

    function catalogueSize(Tier tier) external view returns (uint256) {
        return _entriesByTier[tier].length;
    }

    function catalogueEntry(uint256 entryId) external view returns (CatalogueEntry memory) {
        if (entryId >= _entries.length) revert InvalidEntry();
        return _entries[entryId];
    }

    function rider(uint256 tokenId) external view returns (Rider memory) {
        _requireOwned(tokenId);
        return _riders[tokenId];
    }

    function previousOwnersOf(uint256 tokenId) external view returns (address[] memory) {
        return _previousOwners[tokenId];
    }

    function offer(uint256 offerId) external view returns (Offer memory) {
        return _offers[offerId];
    }

    function ridersOf(address player) public view returns (uint256[] memory ids) {
        uint256 n = balanceOf(player);
        ids = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            ids[i] = tokenOfOwnerByIndex(player, i);
        }
    }

    /// Instant a partir duquel le joueur peut de nouveau deplacer des pilotes (0 s'il n'a jamais agi).
    function readyAt(address player) public view returns (uint64) {
        uint64 last = _lastActionAt[player];
        return last == 0 ? 0 : last + COOLDOWN;
    }

    /// Score d'ecurie : somme des cotes + BONUS_FACTOR x (meilleure vitesse + meilleur freinage
    /// + meilleure regularite parmi ses pilotes). 0 pour une ecurie vide.
    function teamScore(address player) external view returns (uint256 score) {
        uint256[] memory ids = ridersOf(player);
        uint256 bestSpeed;
        uint256 bestBraking;
        uint256 bestConsistency;
        for (uint256 i = 0; i < ids.length; i++) {
            Rider storage r = _riders[ids[i]];
            CatalogueEntry storage e = _entries[r.entryId];
            score += r.value;
            if (e.speed > bestSpeed) bestSpeed = e.speed;
            if (e.braking > bestBraking) bestBraking = e.braking;
            if (e.consistency > bestConsistency) bestConsistency = e.consistency;
        }
        score += BONUS_FACTOR * (bestSpeed + bestBraking + bestConsistency);
    }

    function tierValue(Tier tier) public pure returns (uint32) {
        if (tier == Tier.Espoir) return 100;
        if (tier == Tier.Pro) return 350;
        if (tier == Tier.Champion) return 1200;
        return 4000;
    }

    /// Fiche statique du pilote sur IPFS (ce qui ne change jamais).
    function staticURI(uint256 tokenId) external view returns (string memory) {
        _requireOwned(tokenId);
        return string.concat("ipfs://", _entries[_riders[tokenId].entryId].metadataCID);
    }

    /// Metadonnees completes, assemblees a la demande : la partie fixe vient du catalogue (CID IPFS),
    /// la partie qui change (anciens proprietaires, dates, lock) vient de l'etat du contrat.
    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        _requireOwned(tokenId);
        string memory json = string.concat("{", _jsonStatic(tokenId), ",", _jsonDynamic(tokenId), "}");
        return string.concat("data:application/json;base64,", Base64.encode(bytes(json)));
    }

    function supportsInterface(bytes4 interfaceId) public view override(ERC721Enumerable, IERC165) returns (bool) {
        return interfaceId == bytes4(0x49064906) || super.supportsInterface(interfaceId);
    }

    // ------------------------------------------------------------------ coeur : chaque mouvement

    /// Passage oblige de toute creation, transfert et destruction (OpenZeppelin 5).
    function _update(address to, uint256 tokenId, address auth) internal override returns (address from) {
        // `auth` n'est renseigne que par transferFrom / safeTransferFrom : cession directe interdite.
        if (auth != address(0)) revert DirectTransferDisabled();
        from = _ownerOf(tokenId);
        if (from != address(0)) _requireUnlocked(tokenId);

        super._update(to, tokenId, auth);

        uint64 nowTs = uint64(block.timestamp);
        if (to == address(0)) return from;
        _riders[tokenId].lockedUntil = nowTs + LOCK;
        if (from == address(0)) {
            if (balanceOf(to) > MAX_RIDERS) revert RosterFull(to);
        } else {
            _previousOwners[tokenId].push(from);
            _riders[tokenId].lastTransferAt = nowTs;
            emit MetadataUpdate(tokenId);
        }
    }

    // ------------------------------------------------------------------ aides internes

    function _mintRider(address to, Tier tier, uint32 entryId, uint256[2] memory mergedFrom)
        private
        returns (uint256 tokenId)
    {
        tokenId = _nextTokenId++;
        uint64 nowTs = uint64(block.timestamp);
        Rider storage r = _riders[tokenId];
        r.tier = tier;
        r.value = tierValue(tier);
        r.entryId = entryId;
        r.createdAt = nowTs;
        r.lastTransferAt = nowTs;
        r.mergedFrom = mergedFrom;
        _mint(to, tokenId);
    }

    function _takeEntry(Tier tier) private returns (uint32) {
        uint32[] storage list = _entriesByTier[tier];
        if (list.length == 0) revert CatalogueEmpty(tier);
        uint256 i = _nextEntryIndex[tier];
        _nextEntryIndex[tier] = i + 1;
        return list[i % list.length];
    }

    function _requireCooldown(address player) private view {
        uint64 ready = readyAt(player);
        if (block.timestamp < ready) revert CooldownActive(player, ready);
    }

    function _requireUnlocked(uint256 tokenId) private view {
        uint64 until = _riders[tokenId].lockedUntil;
        if (block.timestamp < until) revert RiderLocked(tokenId, until);
    }

    function _markAction(address player) private {
        _lastActionAt[player] = uint64(block.timestamp);
    }

    function _openOffer(uint256 offerId) private view returns (Offer storage o) {
        o = _offers[offerId];
        if (o.status != OfferStatus.Open) revert OfferNotOpen(offerId);
    }

    function _tierGap(Tier a, Tier b) private pure returns (uint8) {
        return uint8(a) > uint8(b) ? uint8(a) - uint8(b) : uint8(b) - uint8(a);
    }

    function _tierName(Tier tier) private pure returns (string memory) {
        if (tier == Tier.Espoir) return "Espoir";
        if (tier == Tier.Pro) return "Pro";
        if (tier == Tier.Champion) return "Champion";
        return "Legende";
    }

    function _jsonStatic(uint256 tokenId) private view returns (string memory) {
        Rider storage r = _riders[tokenId];
        CatalogueEntry storage e = _entries[r.entryId];
        return string.concat(
            '"name":"', Strings.escapeJSON(e.name),
            '","description":"Pilote de Paddock Mercato, niveau ', _tierName(r.tier),
            '","type":"', _tierName(r.tier),
            '","value":', uint256(r.value).toString(),
            ',"hash":"', e.documentCID,
            '","metadata":"ipfs://', e.metadataCID,
            '","image":"ipfs://', e.imageCID,
            '","attributes":', _jsonAttributes(e)
        );
    }

    function _jsonAttributes(CatalogueEntry storage e) private view returns (string memory) {
        return string.concat(
            '[{"trait_type":"Vitesse","value":', uint256(e.speed).toString(),
            '},{"trait_type":"Freinage","value":', uint256(e.braking).toString(),
            '},{"trait_type":"Regularite","value":', uint256(e.consistency).toString(), "}]"
        );
    }

    function _jsonDynamic(uint256 tokenId) private view returns (string memory) {
        Rider storage r = _riders[tokenId];
        return string.concat(
            '"previousOwners":', _jsonAddresses(_previousOwners[tokenId]),
            ',"createdAt":', uint256(r.createdAt).toString(),
            ',"lastTransferAt":', uint256(r.lastTransferAt).toString(),
            ',"lockedUntil":', uint256(r.lockedUntil).toString(),
            ',"mergedFrom":', _jsonMergedFrom(r.mergedFrom)
        );
    }

    function _jsonAddresses(address[] storage list) private view returns (string memory out) {
        out = "[";
        for (uint256 i = 0; i < list.length; i++) {
            out = string.concat(out, i == 0 ? '"' : ',"', list[i].toChecksumHexString(), '"');
        }
        out = string.concat(out, "]");
    }

    function _jsonMergedFrom(uint256[2] storage ids) private view returns (string memory) {
        if (ids[0] == 0) return "[]";
        return string.concat("[", ids[0].toString(), ",", ids[1].toString(), "]");
    }
}
