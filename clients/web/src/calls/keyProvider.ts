// The call's media key. The engine gives it as base64url text; it is passed
// to LiveKit as that exact string (LiveKit derives the AES-GCM key from it
// with PBKDF2), which is what the iPhone app does with the Swift SDK's
// shared-key provider, so both sides derive the same key. ExternalE2EEKeyProvider
// only sets index 0, so this subclass sets the key at the engine's index.
import { ExternalE2EEKeyProvider, createKeyMaterialFromString } from "livekit-client";

export class CallKeyProvider extends ExternalE2EEKeyProvider {
  private highest = -1;

  get currentIndex(): number {
    return this.highest;
  }

  /** Sets `key` at `index`. Returns false if a newer key is already set. */
  async setKeyAt(key: string, index: number): Promise<boolean> {
    if (typeof key !== "string" || !key) throw new Error("The call key is missing.");
    if (index < this.highest) return false;
    const material = await createKeyMaterialFromString(key);
    this.highest = index;
    this.onSetEncryptionKey(material, undefined, index);
    return true;
  }
}
