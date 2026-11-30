// Runs the email actions of the Firebase JS SDK's Auth against PariBase, in
// two steps, as test/auth/sdk_test.dart starts them: `send` makes the codes,
// which the test reads from the emails, and `confirm` uses them.
//
//     node auth_email.mjs <server URL> <API key> send <email> <email of the link>
//     node auth_email.mjs <server URL> <API key> confirm <email> <email of the link>
//         <verification code> <password reset code> <sign-in link>
import assert from 'node:assert/strict';
import { initializeApp } from 'firebase/app';
import {
  applyActionCode,
  checkActionCode,
  confirmPasswordReset,
  connectAuthEmulator,
  createUserWithEmailAndPassword,
  getAuth,
  isSignInWithEmailLink,
  sendEmailVerification,
  sendPasswordResetEmail,
  sendSignInLinkToEmail,
  signInWithEmailAndPassword,
  signInWithEmailLink,
  signOut,
  verifyPasswordResetCode,
} from 'firebase/auth';

const [url, apiKey, step, email, linkEmail, verifyCode, resetCode, signInLink] =
  process.argv.slice(2);
const app = initializeApp({ apiKey, projectId: 'demo', authDomain: 'localhost' });
const auth = getAuth(app);
connectAuthEmulator(auth, url, { disableWarnings: true });
const continueUrl = 'https://app.example.com/finish';

let name = '';
async function run(title, action) {
  name = title;
  await action();
  console.log(`ok - ${title}`);
}

try {
  if (step === 'send') {
    await run('sendEmailVerification', async () => {
      const { user } = await createUserWithEmailAndPassword(auth, email, 'secret1');
      await sendEmailVerification(user);
    });
    await run('sendPasswordResetEmail', async () => {
      await sendPasswordResetEmail(auth, email, { url: continueUrl });
    });
    await run('sendSignInLinkToEmail', async () => {
      await sendSignInLinkToEmail(auth, linkEmail, {
        url: continueUrl,
        handleCodeInApp: true,
      });
    });
  } else {
    await run('applyActionCode verifies the email', async () => {
      await applyActionCode(auth, verifyCode);
      const { user } = await signInWithEmailAndPassword(auth, email, 'secret1');
      assert.equal(user.emailVerified, true);
      await signOut(auth);
    });
    await run('checkActionCode and verifyPasswordResetCode', async () => {
      const info = await checkActionCode(auth, resetCode);
      assert.equal(info.operation, 'PASSWORD_RESET');
      assert.equal(info.data.email, email);
      assert.equal(await verifyPasswordResetCode(auth, resetCode), email);
    });
    await run('confirmPasswordReset', async () => {
      await confirmPasswordReset(auth, resetCode, 'secret2');
      await assert.rejects(
        signInWithEmailAndPassword(auth, email, 'secret1'),
        (e) => e.code === 'auth/invalid-credential',
      );
      await signInWithEmailAndPassword(auth, email, 'secret2');
      await signOut(auth);
    });
    await run('signInWithEmailLink', async () => {
      assert.equal(isSignInWithEmailLink(auth, signInLink), true);
      const { user } = await signInWithEmailLink(auth, linkEmail, signInLink);
      assert.equal(user.email, linkEmail);
      assert.equal(user.emailVerified, true);
    });
  }
  process.exit(0);
} catch (e) {
  console.error(`not ok - ${name}`);
  console.error(e);
  process.exit(1);
}
