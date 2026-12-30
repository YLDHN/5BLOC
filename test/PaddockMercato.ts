import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { describe, it } from "node:test";
import hre, { network } from "hardhat";
import { getAddress } from "viem";

// Tests vus de l'exterieur, comme l'interface ou un script les verra :
// metadonnees JSON (CA7), echappement du nom, bornes de temps sur un vrai bloc, taille du contrat.

const COOLDOWN = 300n;
const LOCK = 600n;
const TRICKY_NAME = 'Le "Fou" \\ du\nCircuit';

type RiderJson = {
  name: string;
  type: string;
  value: number;
  hash: string;
  metadata: string;
  image: string;
  previousOwners: string[];
  createdAt: number;
  lastTransferAt: number;
  lockedUntil: number;
  mergedFrom: number[];
  attributes: { trait_type: string; value: number }[];
};

function decodeTokenURI(uri: string): RiderJson {
  const prefix = "data:application/json;base64,";
  assert.ok(uri.startsWith(prefix), "tokenURI doit etre un JSON encode en base64");
  return JSON.parse(Buffer.from(uri.slice(prefix.length), "base64").toString("utf8"));
}

describe("PaddockMercato (TypeScript)", async function () {
  const { viem, networkHelpers } = await network.create();
  const [owner, alice, bob] = await viem.getWalletClients();

  async function deployGame() {
    const pm = await viem.deployContract("PaddockMercato", [4, COOLDOWN, LOCK]);
    const entry = (name: string, s: number, b: number, c: number) => ({
      name,
      imageCID: `bafyimg${s}`,
      documentCID: `bafydoc${s}`,
      metadataCID: `bafymeta${s}`,
      speed: s,
      braking: b,
      consistency: c,
    });
    await pm.write.addCatalogueEntry([0, entry(TRICKY_NAME, 61, 55, 70)]);
    await pm.write.addCatalogueEntry([0, entry("Nico Varela", 58, 66, 61)]);
    await pm.write.addCatalogueEntry([1, entry("Iker Solano", 74, 71, 77)]);
    await pm.write.addCatalogueEntry([2, entry("Elio Marchetti", 83, 88, 85)]);
    await pm.write.addCatalogueEntry([3, entry("Kaito Mori", 95, 93, 96)]);
    return { pm };
  }

  // Sous --coverage, Hardhat remplace le code compile par une version instrumentee (plus grosse) :
  // la mesure n'aurait pas de sens. Le test tourne dans la suite normale (npx hardhat test).
  const coverageRun = hre.globalOptions.coverage === true;
  it("contrat deployable : taille sous la limite de 24 576 octets (EIP-170)", {
    skip: coverageRun ? "taille non mesurable sur le code instrumente par la couverture" : false,
  }, async function () {
    const artifact = JSON.parse(
      await readFile(new URL("../artifacts/contracts/PaddockMercato.sol/PaddockMercato.json", import.meta.url), "utf8"),
    );
    const size = (artifact.deployedBytecode.length - 2) / 2;
    assert.ok(size > 0 && size < 24_576, `taille ${size} octets`);
  });

  it("CA7 : tokenURI contient tous les champs exiges par l'enonce", async function () {
    const { pm } = await networkHelpers.loadFixture(deployGame);
    await pm.write.recruit({ account: alice.account });
    const meta = decodeTokenURI(await pm.read.tokenURI([1n]));
    for (const key of ["name", "type", "value", "hash", "previousOwners", "createdAt", "lastTransferAt"]) {
      assert.ok(key in meta, `champ manquant : ${key}`);
    }
    assert.equal(meta.type, "Espoir");
    assert.equal(meta.value, 100);
    assert.equal(meta.hash, "bafydoc61", "hash = CID du document lie");
    assert.equal(meta.metadata, "ipfs://bafymeta61");
    assert.equal(meta.image, "ipfs://bafyimg61");
    assert.deepEqual(meta.previousOwners, []);
    assert.equal(meta.createdAt, meta.lastTransferAt);
    assert.equal(meta.lockedUntil, meta.createdAt + Number(LOCK));
    assert.deepEqual(meta.mergedFrom, []);
    assert.deepEqual(
      meta.attributes.map((a) => a.trait_type),
      ["Vitesse", "Freinage", "Regularite"],
    );
  });

  it("le nom est echappe : guillemets, antislash et saut de ligne gardent un JSON valide", async function () {
    const { pm } = await networkHelpers.loadFixture(deployGame);
    await pm.write.recruit({ account: alice.account });
    const meta = decodeTokenURI(await pm.read.tokenURI([1n]));
    assert.equal(meta.name, TRICKY_NAME);
  });

  it("CA7 : apres un echange, previousOwners et lastTransferAt sont a jour dans le JSON", async function () {
    const { pm } = await networkHelpers.loadFixture(deployGame);
    await pm.write.recruit({ account: alice.account });
    await pm.write.recruit({ account: bob.account });
    await networkHelpers.time.increase(LOCK);
    await pm.write.proposeTrade([1n, 2n], { account: alice.account });
    await pm.write.acceptTrade([1n], { account: bob.account });
    const at = await networkHelpers.time.latest();
    const meta = decodeTokenURI(await pm.read.tokenURI([1n]));
    assert.deepEqual(meta.previousOwners, [getAddress(alice.account.address)]);
    assert.equal(meta.lastTransferAt, at);
  });

  it("CA7 : un pilote issu d'une fusion indique ses deux pilotes d'origine", async function () {
    const { pm } = await networkHelpers.loadFixture(deployGame);
    await pm.write.recruit({ account: alice.account });
    await networkHelpers.time.increase(LOCK);
    await pm.write.recruit({ account: alice.account });
    await networkHelpers.time.increase(LOCK);
    await pm.write.merge([1n, 2n], { account: alice.account });
    const meta = decodeTokenURI(await pm.read.tokenURI([3n]));
    assert.equal(meta.type, "Pro");
    assert.equal(meta.value, 350);
    assert.deepEqual(meta.mergedFrom, [1, 2]);
  });

  it("CA2 sur un vrai bloc : recrutement refuse a 299 s, accepte a 300 s", async function () {
    const { pm } = await networkHelpers.loadFixture(deployGame);
    await pm.write.recruit({ account: alice.account });
    const t0 = BigInt(await networkHelpers.time.latest());
    // setNextBlockTimestamp fixe l'heure du prochain bloc sans en miner un (time.increase en minerait un).
    await networkHelpers.time.setNextBlockTimestamp(t0 + COOLDOWN - 1n);
    await viem.assertions.revertWithCustomErrorWithArgs(
      pm.write.recruit({ account: alice.account }),
      pm,
      "CooldownActive",
      [getAddress(alice.account.address), t0 + COOLDOWN],
    );
    await networkHelpers.time.setNextBlockTimestamp(t0 + COOLDOWN);
    await pm.write.recruit({ account: alice.account });
    assert.equal(await pm.read.balanceOf([alice.account.address]), 2n);
  });

  it("CA3 sur un vrai bloc : proposition refusee a 599 s, acceptee a 600 s", async function () {
    const { pm } = await networkHelpers.loadFixture(deployGame);
    await pm.write.recruit({ account: bob.account });
    await pm.write.recruit({ account: alice.account });
    const t0 = BigInt(await networkHelpers.time.latest());
    await networkHelpers.time.setNextBlockTimestamp(t0 + LOCK - 1n);
    await viem.assertions.revertWithCustomErrorWithArgs(
      pm.write.proposeTrade([2n, 1n], { account: alice.account }),
      pm,
      "RiderLocked",
      [2n, t0 + LOCK],
    );
    await networkHelpers.time.setNextBlockTimestamp(t0 + LOCK);
    await pm.write.proposeTrade([2n, 1n], { account: alice.account });
  });

  it("CA8 : seul le proprietaire ajoute au catalogue", async function () {
    const { pm } = await networkHelpers.loadFixture(deployGame);
    await viem.assertions.revertWithCustomErrorWithArgs(
      pm.write.addCatalogueEntry(
        [0, { name: "X", imageCID: "a", documentCID: "b", metadataCID: "c", speed: 1, braking: 1, consistency: 1 }],
        { account: alice.account },
      ),
      pm,
      "OwnableUnauthorizedAccount",
      [getAddress(alice.account.address)],
    );
    assert.equal(await pm.read.owner(), getAddress(owner.account.address));
  });

  it("CA7 : le type affiche suit le niveau jusqu'a Legende (un seul joueur, 4 pilotes au plus)", async function () {
    const { pm } = await networkHelpers.loadFixture(deployGame);
    const types: string[] = [];
    // Fabrique un pilote du niveau `tier` par fusions successives et renvoie son identifiant.
    async function build(tier: number): Promise<bigint> {
      if (tier === 0) {
        await pm.write.recruit({ account: alice.account });
        await networkHelpers.time.increase(LOCK);
        return (await pm.read.ridersOf([alice.account.address])).at(-1)!;
      }
      const a = await build(tier - 1);
      const b = await build(tier - 1);
      await pm.write.merge([a, b], { account: alice.account });
      await networkHelpers.time.increase(LOCK);
      const id = (await pm.read.ridersOf([alice.account.address])).at(-1)!;
      types.push(decodeTokenURI(await pm.read.tokenURI([id])).type);
      return id;
    }
    const legend = await build(3);
    const meta = decodeTokenURI(await pm.read.tokenURI([legend]));
    assert.equal(meta.type, "Legende");
    assert.equal(meta.value, 4000);
    assert.ok(types.includes("Pro") && types.includes("Champion"));
    assert.equal(await pm.read.balanceOf([alice.account.address]), 1n);
  });
});
