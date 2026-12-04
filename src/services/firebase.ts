import { initializeApp, getApps, getApp, type FirebaseApp } from 'firebase/app';
import {
  getAuth,
  GoogleAuthProvider,
  signInWithPopup,
  signOut,
  signInWithEmailAndPassword,
  createUserWithEmailAndPassword,
  sendEmailVerification,
  sendPasswordResetEmail,
  updateProfile,
  reload,
  onAuthStateChanged,
  onIdTokenChanged,
  type Auth,
  type User as FirebaseUser,
} from 'firebase/auth';
import firebaseAppletConfig from '../../firebase-applet-config.json';

function isNonPlaceholder(val?: string): boolean {
  const trimmed = (val || '').trim();
  if (!trimmed) return false;
  return (
    !trimmed.includes('replace-with-') &&
    !trimmed.includes('your-new-firebase') &&
    !trimmed.includes('your-new-project') &&
    !trimmed.includes('remixed-project-id')
  );
}

const envConfig = {
  apiKey: (import.meta.env.VITE_FIREBASE_API_KEY || '').trim(),
  authDomain: (import.meta.env.VITE_FIREBASE_AUTH_DOMAIN || '').trim(),
  projectId: (import.meta.env.VITE_FIREBASE_PROJECT_ID || '').trim(),
  appId: (import.meta.env.VITE_FIREBASE_APP_ID || '').trim(),
  messagingSenderId: (import.meta.env.VITE_FIREBASE_MESSAGING_SENDER_ID || '').trim(),
  storageBucket: (import.meta.env.VITE_FIREBASE_STORAGE_BUCKET || '').trim() || undefined,
  measurementId: (import.meta.env.VITE_FIREBASE_MEASUREMENT_ID || '').trim() || undefined,
};

const hasCompleteEnvConfig = Boolean(
  isNonPlaceholder(envConfig.apiKey) &&
    isNonPlaceholder(envConfig.authDomain) &&
    isNonPlaceholder(envConfig.projectId) &&
    isNonPlaceholder(envConfig.appId) &&
    isNonPlaceholder(envConfig.messagingSenderId)
);

const appletConfig = {
  apiKey: (firebaseAppletConfig?.apiKey || '').trim(),
  authDomain: (firebaseAppletConfig?.authDomain || '').trim(),
  projectId: (firebaseAppletConfig?.projectId || '').trim(),
  appId: (firebaseAppletConfig?.appId || '').trim(),
  messagingSenderId: (firebaseAppletConfig?.messagingSenderId || '').trim(),
  storageBucket: (firebaseAppletConfig?.storageBucket || '').trim() || undefined,
  measurementId:
    ((firebaseAppletConfig as { measurementId?: string })?.measurementId || '').trim() || undefined,
};

const hasCompleteAppletConfig = Boolean(
  isNonPlaceholder(appletConfig.apiKey) &&
    isNonPlaceholder(appletConfig.authDomain) &&
    isNonPlaceholder(appletConfig.projectId) &&
    isNonPlaceholder(appletConfig.appId) &&
    isNonPlaceholder(appletConfig.messagingSenderId)
);

const resolvedConfig = hasCompleteEnvConfig ? envConfig : appletConfig;

// Firebase is used strictly for Authentication (firebase/auth) and optional Web Analytics.
// All persistent database records, groups, apps, proofs, chat, and files live on Supabase PostgreSQL + Storage.
export const isFirebaseConfigured = hasCompleteEnvConfig || hasCompleteAppletConfig;
export const firebaseProjectId = isFirebaseConfigured ? resolvedConfig.projectId : '';

let appInstance: FirebaseApp | null = null;
let authInstance: Auth | null = null;

if (isFirebaseConfigured) {
  try {
    appInstance =
      getApps().length > 0
        ? getApp()
        : initializeApp({
            apiKey: resolvedConfig.apiKey,
            authDomain: resolvedConfig.authDomain,
            projectId: resolvedConfig.projectId,
            appId: resolvedConfig.appId,
            messagingSenderId: resolvedConfig.messagingSenderId,
            ...(resolvedConfig.storageBucket ? { storageBucket: resolvedConfig.storageBucket } : {}),
            ...(resolvedConfig.measurementId ? { measurementId: resolvedConfig.measurementId } : {}),
          });
    authInstance = getAuth(appInstance);
    authInstance.languageCode = 'ar';

    if (typeof window !== 'undefined' && resolvedConfig.measurementId && appInstance) {
      const targetApp = appInstance;
      void import('firebase/analytics')
        .then(async ({ isSupported, getAnalytics }) => {
          if (await isSupported()) {
            getAnalytics(targetApp);
          }
        })
        .catch(() => {
          // Ignore analytics errors when blocked by browser privacy extensions
        });
    }
  } catch (err) {
    console.warn('[TestHub] Firebase Auth initialization warning:', err);
    appInstance = null;
    authInstance = null;
  }
} else {
  console.warn(
    '[TestHub] Firebase Auth configuration is incomplete. Set VITE_FIREBASE_* values or valid firebase-applet-config.json.'
  );
}

export const app = appInstance;
export const auth = authInstance;

export const googleProvider = new GoogleAuthProvider();
googleProvider.setCustomParameters({ prompt: 'select_account' });

export {
  signInWithPopup,
  signOut,
  signInWithEmailAndPassword,
  createUserWithEmailAndPassword,
  sendEmailVerification,
  sendPasswordResetEmail,
  updateProfile,
  reload,
  onAuthStateChanged,
  onIdTokenChanged,
};
export type { FirebaseUser };