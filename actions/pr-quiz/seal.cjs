// The questions file on its way from the job that ran the model to the one that
// publishes. The file holds the answers, and an artifact is readable by everyone
// who can read the repository, so it travels encrypted. The job with the model
// may not hold PR_QUIZ_KEY either, so it gets a public key: it can seal and
// cannot open.
//
//   node seal.cjs key             (KEY, SEAL_CONTEXT) -> the public key, hex
//   node seal.cjs seal IN OUT     (SEAL_TO)           -> OUT, sealed
//   node seal.cjs open IN         (KEY, SEAL_CONTEXT) -> the content, on stdout
//
// X25519 to a key derived from KEY for this one run (SEAL_CONTEXT), then
// AES-256-GCM. Nothing is stored: the publishing job derives the same key again.
// Secrets come from the environment, never from an argument.
'use strict';
const c = require('node:crypto');
const fs = require('node:fs');

const PRIVATE = Buffer.from('302e020100300506032b656e04220420', 'hex'); // PKCS#8 before the 32 bytes
const PUBLIC = Buffer.from('302a300506032b656e032100', 'hex'); // SPKI before the 32 bytes
const need = (name) => process.env[name] || die(`no ${name}`);
const die = (why) => { console.error(`::error::quiz seal: ${why}`); process.exit(1); };

const raw = (publicKey) => publicKey.export({ format: 'der', type: 'spki' }).subarray(-32);
const peer = (bytes) => c.createPublicKey({ key: Buffer.concat([PUBLIC, bytes]), format: 'der', type: 'spki' });
const own = () => {
  const seed = c.hkdfSync('sha256', need('KEY'), '', `quiz-seal/1|${need('SEAL_CONTEXT')}`, 32);
  return c.createPrivateKey({ key: Buffer.concat([PRIVATE, Buffer.from(seed)]), format: 'der', type: 'pkcs8' });
};
// Both public keys go into the derivation, so a sealed file fits one pair only.
const secret = (privateKey, publicKey, from, to) => Buffer.from(
  c.hkdfSync('sha256', c.diffieHellman({ privateKey, publicKey }), '', Buffer.concat([from, to]), 32));

const [command, input, output] = process.argv.slice(2);
try {
  if (command === 'key') {
    process.stdout.write(raw(c.createPublicKey(own())).toString('hex'));
  } else if (command === 'seal') {
    const to = Buffer.from(need('SEAL_TO'), 'hex');
    if (to.length !== 32) die('SEAL_TO is not a public key');
    const { privateKey, publicKey } = c.generateKeyPairSync('x25519');
    const from = raw(publicKey);
    const iv = c.randomBytes(12);
    const box = c.createCipheriv('aes-256-gcm', secret(privateKey, peer(to), from, to), iv);
    const text = Buffer.concat([box.update(fs.readFileSync(input)), box.final()]);
    fs.writeFileSync(output, Buffer.concat([from, iv, box.getAuthTag(), text]).toString('base64'));
  } else if (command === 'open') {
    const all = Buffer.from(fs.readFileSync(input, 'utf8'), 'base64');
    if (all.length < 60) die('the sealed file is too short');
    const from = all.subarray(0, 32);
    const key = own();
    const box = c.createDecipheriv('aes-256-gcm', secret(key, peer(from), from, raw(c.createPublicKey(key))), all.subarray(32, 44));
    box.setAuthTag(all.subarray(44, 60));
    process.stdout.write(Buffer.concat([box.update(all.subarray(60)), box.final()]));
  } else {
    die('key | seal IN OUT | open IN');
  }
} catch {
  // Not the reason: it could quote what it read.
  die(`${command} failed`);
}
