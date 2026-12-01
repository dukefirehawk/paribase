// Signs in with an OpenID provider's ID tokens through the Firebase JS SDK,
// as test/auth/sdk_test.dart starts it:
//
//     node auth_idp.mjs <server URL> <API key> <ID token> <another ID token>
import assert from 'node:assert/strict';
import { initializeApp } from 'firebase/app';
import {
  connectAuthEmulator,
  getAuth,
  linkWithCredential,
  OAuthProvider,
  signInAnonymously,
  signInWithCredential,
  signOut,
  unlink,
} from 'firebase/auth';

const [url, apiKey, idToken, otherIdToken] = process.argv.slice(2);
const app = initializeApp({ apiKey, projectId: 'demo', authDomain: 'localhost' });
const auth = getAuth(app);
connectAuthEmulator(auth, url, { disableWarnings: true });
const provider = new OAuthProvider('oidc.test');

let name = '';
async function run(title, action) {
  name = title;
  await action();
  console.log(`ok - ${title}`);
}

try {
  let uid;
  await run('signInWithCredential', async () => {
    const result = await signInWithCredential(auth, provider.credential({ idToken }));
    uid = result.user.uid;
    assert.equal(result.user.providerData[0].providerId, 'oidc.test');
    assert.equal(result.user.email, 'idp@example.com');
    assert.equal(result.user.emailVerified, true);
    const token = await result.user.getIdTokenResult();
    assert.equal(token.signInProvider, 'oidc.test');
    await signOut(auth);
  });

  await run('signInWithCredential again signs in the same user', async () => {
    const result = await signInWithCredential(auth, provider.credential({ idToken }));
    assert.equal(result.user.uid, uid);
    await signOut(auth);
  });

  await run('linkWithCredential, then unlink', async () => {
    const { user } = await signInAnonymously(auth);
    const linked = await linkWithCredential(user, provider.credential({ idToken: otherIdToken }));
    assert.equal(linked.user.uid, user.uid);
    assert.equal(linked.user.isAnonymous, false);
    assert.deepEqual(linked.user.providerData.map((p) => p.providerId), ['oidc.test']);
    const unlinked = await unlink(linked.user, 'oidc.test');
    assert.deepEqual(unlinked.providerData, []);
  });

  process.exit(0);
} catch (e) {
  console.error(`not ok - ${name}`);
  console.error(e);
  process.exit(1);
}
