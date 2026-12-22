import sshTunnel from 'libsshtunnel.so';

const KEY_COMMENT = 'mac-remote-pad';

/** Returns a new Ed25519 private key without a passphrase; throws when the system cannot generate one. */
export function generateSshKey(): string {
  return sshTunnel.generateEd25519Key(KEY_COMMENT);
}

/** "type base64", as exchanged with the Mac; empty when the key format does not expose its public half. */
export function sshPublicKeyOf(privateKey: string): string {
  return sshTunnel.publicKeyOf(privateKey);
}

/** The authorized_keys line for a `sshPublicKeyOf` result. */
export function sshAuthorizedKeysLine(publicKey: string): string {
  return `${publicKey} ${KEY_COMMENT}`;
}

/** Same text as `ssh-keygen -l`, for comparison with the one shown on the Mac. */
export function sshFingerprintOf(publicKey: string): string {
  return sshTunnel.fingerprintOf(publicKey);
}

/**
 * Shell command that authorizes `publicKey` for the user running it. The leading newline protects
 * an existing last line that lacks one.
 */
export function sshAuthorizeCommand(publicKey: string): string {
  return `mkdir -p ~/.ssh && chmod 700 ~/.ssh && printf '\\n%s\\n' '${sshAuthorizedKeysLine(publicKey)}' >> ~/.ssh/authorized_keys` +
    ' && chmod 600 ~/.ssh/authorized_keys';
}
