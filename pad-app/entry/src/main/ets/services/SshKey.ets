import sshTunnel from 'libsshtunnel.so';

const KEY_COMMENT = 'mac-remote-pad';

/** Returns a new Ed25519 private key without a passphrase; throws when the system cannot generate one. */
export function generateSshKey(): string {
  return sshTunnel.generateEd25519Key(KEY_COMMENT);
}

/** The authorized_keys line; empty when the key format does not expose its public half. */
export function sshPublicKeyOf(privateKey: string): string {
  const publicKey = sshTunnel.publicKeyOf(privateKey);
  return publicKey.length > 0 ? `${publicKey} ${KEY_COMMENT}` : '';
}

/**
 * Shell command that authorizes `publicKey` for the user running it. The leading newline protects
 * an existing last line that lacks one.
 */
export function sshAuthorizeCommand(publicKey: string): string {
  return `mkdir -p ~/.ssh && chmod 700 ~/.ssh && printf '\\n%s\\n' '${publicKey}' >> ~/.ssh/authorized_keys` +
    ' && chmod 600 ~/.ssh/authorized_keys';
}
