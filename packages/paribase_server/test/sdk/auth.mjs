// Runs the Firebase JS SDK's Auth against PariBase, connected with the
// emulator hook, as test/auth/sdk_test.dart starts it:
//
//     node auth.mjs <server URL> <API key> <custom token>
//
// It exits with 0 if every step works, and prints the step that failed
// otherwise.
import assert from 'node:assert/strict';
import { initializeApp } from 'firebase/app';
import {
  connectAuthEmulator,
  createUserWithEmailAndPassword,
  deleteUser,
  EmailAuthProvider,
  getAuth,
  linkWithCredential,
  signInAnonymously,
  signInWithCustomToken,
  signInWithEmailAndPassword,
  signOut,
  updatePassword,
  updateProfile,
} from 'firebase/auth';

const [url, apiKey, customToken] = process.argv.slice(2);
const app = initializeApp({ apiKey, projectId: 'demo', authDomain: 'localhost' });
const auth = getAuth(app);
connectAuthEmulator(auth, url, { disableWarnings: true });

let step = '';
async function run(name, action) {
  step = name;
  await action();
  console.log(`ok - ${name}`);
}

try {
  const email = `sdk-${Date.now()}@example.com`;

  await run('createUserWithEmailAndPassword', async () => {
    const { user } = await createUserWithEmailAndPassword(auth, email, 'secret1');
    assert.equal(user.email, email);
    assert.equal(user.isAnonymous, false);
    const result = await user.getIdTokenResult();
    assert.equal(result.signInProvider, 'password');
    assert.equal(result.claims.email, email);
  });

  await run('updateProfile', async () => {
    await updateProfile(auth.currentUser, { displayName: 'SDK User' });
    await auth.currentUser.reload();
    assert.equal(auth.currentUser.displayName, 'SDK User');
  });

  await run('getIdToken(true) refreshes the token', async () => {
    const before = await auth.currentUser.getIdTokenResult();
    await new Promise((resolve) => setTimeout(resolve, 1100));
    const after = await auth.currentUser.getIdTokenResult(true);
    assert.ok(Date.parse(after.issuedAtTime) > Date.parse(before.issuedAtTime));
    assert.equal(after.authTime, before.authTime);
  });

  await run('updatePassword, then signInWithEmailAndPassword', async () => {
    await updatePassword(auth.currentUser, 'secret2');
    await signOut(auth);
    await assert.rejects(
      signInWithEmailAndPassword(auth, email, 'secret1'),
      (e) => e.code === 'auth/invalid-credential',
    );
    const { user } = await signInWithEmailAndPassword(auth, email, 'secret2');
    assert.equal(user.displayName, 'SDK User');
  });

  await run('createUserWithEmailAndPassword with a taken email', async () => {
    await assert.rejects(
      createUserWithEmailAndPassword(auth, email, 'secret1'),
      (e) => e.code === 'auth/email-already-in-use',
    );
  });

  await run('a weak password', async () => {
    await assert.rejects(
      createUserWithEmailAndPassword(auth, `weak-${email}`, '123'),
      (e) => e.code === 'auth/weak-password',
    );
  });

  await run('deleteUser', async () => {
    await deleteUser(auth.currentUser);
    assert.equal(auth.currentUser, null);
    await assert.rejects(
      signInWithEmailAndPassword(auth, email, 'secret2'),
      (e) => e.code === 'auth/invalid-credential',
    );
  });

  await run('signInAnonymously, then link to an email', async () => {
    const { user } = await signInAnonymously(auth);
    assert.equal(user.isAnonymous, true);
    const uid = user.uid;
    const linked = await linkWithCredential(
      user,
      EmailAuthProvider.credential(`linked-${email}`, 'secret1'),
    );
    assert.equal(linked.user.uid, uid);
    assert.equal(linked.user.isAnonymous, false);
    await deleteUser(linked.user);
  });

  await run('signInWithCustomToken', async () => {
    const { user } = await signInWithCustomToken(auth, customToken);
    assert.equal(user.uid, 'sdk-custom-user');
    const result = await user.getIdTokenResult();
    assert.equal(result.claims.role, 'editor');
    assert.equal(result.signInProvider, 'custom');
    await deleteUser(user);
  });

  process.exit(0);
} catch (e) {
  console.error(`not ok - ${step}`);
  console.error(e);
  process.exit(1);
}
