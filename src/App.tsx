import React, { Suspense, lazy } from 'react';
import { AppProvider, useApp } from './context/AppContext';
import { Header } from './components/layout/Header';
import { TestCardGrid } from './components/cards/TestCardGrid';
import { ToastContainer } from './components/common/ToastContainer';
import { ErrorBoundary } from './components/common/ErrorBoundary';
import { isFirebaseConfigured } from './services/firebase';
import { isSupabaseConfigured } from './services/supabase';
import { AlertTriangle } from 'lucide-react';

const AuthModal = lazy(() =>
  import('./components/modals/AuthModal').then((m) => ({ default: m.AuthModal }))
);
const CreateTestModal = lazy(() =>
  import('./components/modals/CreateTestModal').then((m) => ({ default: m.CreateTestModal }))
);
const NotificationsModal = lazy(() =>
  import('./components/modals/NotificationsModal').then((m) => ({ default: m.NotificationsModal }))
);
const AdminDashboardModal = lazy(() =>
  import('./components/modals/AdminDashboardModal').then((m) => ({ default: m.AdminDashboardModal }))
);
const WalletModal = lazy(() =>
  import('./components/modals/WalletModal').then((m) => ({ default: m.WalletModal }))
);
const AppTestingWorkspaceModal = lazy(() =>
  import('./components/modals/AppTestingWorkspaceModal').then((m) => ({
    default: m.AppTestingWorkspaceModal,
  }))
);
const ViolationsAndTrustModal = lazy(() =>
  import('./components/modals/ViolationsAndTrustModal').then((m) => ({
    default: m.ViolationsAndTrustModal,
  }))
);

const MainLayout: React.FC = () => {
  const {
    isAuthModalOpen,
    isCreateTestModalOpen,
    isNotificationsModalOpen,
    isAdminDashboardOpen,
    isWalletModalOpen,
    isTestingWorkspaceOpen,
    isViolationsModalOpen,
  } = useApp();

  const missingEnvNotice = !isFirebaseConfigured || !isSupabaseConfigured;

  return (
    <div
      className="min-h-screen bg-slate-950 flex flex-col font-tajawal selection:bg-purple-500 selection:text-white overflow-x-hidden"
      dir="rtl"
    >
      <Header />

      <main className="flex-1 max-w-7xl w-full mx-auto p-3.5 sm:p-6 space-y-4">
        {missingEnvNotice && (
          <div className="rounded-2xl border border-amber-500/40 bg-amber-950/35 px-4 py-3 text-xs text-amber-200 flex items-start gap-3">
            <AlertTriangle className="w-4 h-4 text-amber-400 shrink-0 mt-0.5" />
            <div className="space-y-1">
              <p className="font-black text-amber-300">
                متغيرات البيئة السحابية غير مضبوطة بعد
              </p>
              <p className="leading-relaxed text-amber-100/90">
                {!isFirebaseConfigured && !isSupabaseConfigured
                  ? 'يرجى ضبط متغيرات Firebase الجديدة (VITE_FIREBASE_*) ومتغيرات Supabase الجديدة (VITE_SUPABASE_URL, VITE_SUPABASE_ANON_KEY) في ملف .env.local أو إعدادات البيئة.'
                  : !isFirebaseConfigured
                    ? 'يرجى ضبط متغيرات Firebase الجديدة (VITE_FIREBASE_API_KEY, VITE_FIREBASE_AUTH_DOMAIN, VITE_FIREBASE_PROJECT_ID, VITE_FIREBASE_APP_ID, VITE_FIREBASE_MESSAGING_SENDER_ID) في ملف .env.local أو إعدادات البيئة.'
                    : 'يرجى ضبط متغيرات Supabase الجديدة (VITE_SUPABASE_URL, VITE_SUPABASE_ANON_KEY) في ملف .env.local أو إعدادات البيئة.'}
              </p>
            </div>
          </div>
        )}
        <TestCardGrid />
      </main>

      <footer className="bg-slate-900 border-t border-slate-800 py-6 text-center text-xs text-slate-400">
        <div className="max-w-7xl mx-auto px-4">
          <p>© 2026 TestHub – منصة الاختبارات الفردية لتطبيقات أندرويد بنظام النجوم</p>
        </div>
      </footer>

      <Suspense fallback={null}>
        {isAuthModalOpen && <AuthModal />}
        {isCreateTestModalOpen && <CreateTestModal />}
        {isNotificationsModalOpen && <NotificationsModal />}
        {isAdminDashboardOpen && <AdminDashboardModal />}
        {isWalletModalOpen && <WalletModal />}
        {isTestingWorkspaceOpen && <AppTestingWorkspaceModal />}
        {isViolationsModalOpen && <ViolationsAndTrustModal />}
      </Suspense>

      <ToastContainer />
    </div>
  );
};

export default function App() {
  return (
    <ErrorBoundary>
      <AppProvider>
        <MainLayout />
      </AppProvider>
    </ErrorBoundary>
  );
}