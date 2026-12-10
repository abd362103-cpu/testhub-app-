import React, {
  createContext,
  useContext,
  useEffect,
  useState,
  useMemo,
  useRef,
  useCallback,
} from 'react';
import {
  UserAccount,
  TestCard,
  NotificationItem,
  UserReview,
  UserTrustProfile,
  TrustTier,
  CreateCardStage,
  AnnouncementMarqueeSettings,
  StaffRole,
  StaffPermissionKey,
  StaffPermissions,
  StarSystemSettings,
  UserWallet,
  IndividualTestTask,
  IndividualProof,
  StarTransaction,
  StarTransfer,
  UserViolation,
  PublishIndividualCardResult,
  StartIndividualTestResult,
  AdminStarDashboardState,
} from '../types';
import type { Session, User as SupabaseAuthUser } from '@supabase/supabase-js';
import {
  supabaseData,
  playNotificationChime,
  DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS,
  DEFAULT_STAR_SYSTEM_SETTINGS,
} from '../services/supabaseDataService';
import { supabaseAuthService } from '../services/supabaseAuthService';
import {
  supabase,
  isSupabaseConfigured,
  setActiveSupabaseAuthSession,
  getCurrentAuthUid,
  getCurrentAuthEmail,
  isCurrentAuthEmailVerified,
  isSupabaseUserEmailVerified,
  formatSupabaseError,
  CreateCardDiagnosticException,
  CREATE_CARD_STAGE_LABELS,
  AuthSyncDiagnosticError,
  sanitizeDiagnosticText,
  isIdentityConflictError,
  syncSupabaseRealtimeAuth,
  getEffectiveSessionUserId,
  hasResolvedSessionIdentityFor,
  clearResolvedSessionIdentity,
  supabaseUrl,
  supabaseAnonKey,
} from '../services/supabase';
import { clearSignedUrlCache } from '../services/imageService';
import { clearAppImageCaches } from '../components/common/AppImage';

const DEFAULT_AVATAR =
  'https://images.unsplash.com/photo-1534528741775-53994a69daeb?w=120&auto=format&fit=crop&q=80';

const USER_PREVIEW_STORAGE_PREFIX = 'testhub_user_preview_';

function getSafeHttpAvatar(avatarUrl?: string): string | undefined {
  if (!avatarUrl) return undefined;
  if (
    (avatarUrl.startsWith('https://') || avatarUrl.startsWith('http://')) &&
    avatarUrl.length <= 1800
  ) {
    return avatarUrl;
  }
  return undefined;
}

function clearUserPreviewCache(uid?: string | null): void {
  if (typeof window === 'undefined' || !window.localStorage) return;
  try {
    if (uid) {
      window.localStorage.removeItem(`${USER_PREVIEW_STORAGE_PREFIX}${uid}`);
      return;
    }
    const keysToRemove: string[] = [];
    for (let i = 0; i < window.localStorage.length; i++) {
      const key = window.localStorage.key(i);
      if (key && key.startsWith(USER_PREVIEW_STORAGE_PREFIX)) {
        keysToRemove.push(key);
      }
    }
    for (const key of keysToRemove) {
      window.localStorage.removeItem(key);
    }
  } catch {
    // Ignore storage errors
  }
}

function isSameUserAccount(a: UserAccount | null, b: UserAccount): boolean {
  if (!a) return false;
  const aBadges = Array.isArray(a.userBadges) ? a.userBadges.join('|') : '';
  const bBadges = Array.isArray(b.userBadges) ? b.userBadges.join('|') : '';
  const aPerms = JSON.stringify(a.staffPermissions || {});
  const bPerms = JSON.stringify(b.staffPermissions || {});
  return (
    a.id === b.id &&
    a.email === b.email &&
    a.name === b.name &&
    a.avatarUrl === b.avatarUrl &&
    a.isEmailVerified === b.isEmailVerified &&
    a.isAdmin === b.isAdmin &&
    a.isBanned === b.isBanned &&
    a.isRestricted === b.isRestricted &&
    Boolean(a.isVerifiedBadge) === Boolean(b.isVerifiedBadge) &&
    (a.staffRole || 'user') === (b.staffRole || 'user') &&
    aBadges === bBadges &&
    aPerms === bPerms
  );
}

function getErrorInfo(err: unknown): { code: string; message: string } {
  if (err instanceof Error) {
    const withCode = err as Error & { code?: unknown };
    return {
      code: typeof withCode.code === 'string' ? withCode.code : '',
      message: err.message || '',
    };
  }
  if (typeof err === 'object' && err !== null) {
    const obj = err as { code?: unknown; message?: unknown };
    return {
      code: typeof obj.code === 'string' ? obj.code : '',
      message: typeof obj.message === 'string' ? obj.message : '',
    };
  }
  return { code: '', message: typeof err === 'string' ? err : '' };
}

function mapAuthErrorMessage(err: unknown, fallback: string): string {
  if (err instanceof AuthSyncDiagnosticError) {
    return err.message;
  }
  if (isIdentityConflictError(err)) {
    return err instanceof Error && err.message
      ? err.message
      : 'تعارض في هوية الحساب: البريد الإلكتروني مسجل مسبقاً بمعرّف حساب مختلف في قاعدة البيانات. تم إيقاف المزامنة لحماية بيانات الحساب الأصلي وعدم نقل الملكية تلقائياً.';
  }
  const { code, message: rawMessage } = getErrorInfo(err);
  const safeRawMessage = sanitizeDiagnosticText(rawMessage);
  const lowerMsg = safeRawMessage.toLowerCase();
  const lowerCode = code.toLowerCase();

  if (
    lowerMsg.includes('auth_role_not_authenticated') ||
    lowerMsg.includes('invalid_jwt_role_claim') ||
    lowerMsg.includes('pgrst') ||
    lowerMsg.includes('42501')
  ) {
    return safeRawMessage;
  }

  if (
    lowerCode === 'user_already_exists' ||
    lowerCode === 'email_exists' ||
    lowerCode === 'auth/email-already-in-use' ||
    lowerMsg.includes('user already registered') ||
    lowerMsg.includes('already been registered')
  ) {
    return 'هذا البريد الإلكتروني مسجل بالفعل. يمكنك تسجيل الدخول مباشرة.';
  }

  if (
    lowerCode === 'invalid_credentials' ||
    lowerCode === 'auth/invalid-credential' ||
    lowerCode === 'auth/wrong-password' ||
    lowerCode === 'auth/user-not-found' ||
    lowerMsg.includes('invalid login credentials')
  ) {
    return 'البريد الإلكتروني أو كلمة المرور غير صحيحة.';
  }

  if (lowerCode === 'email_not_confirmed' || lowerMsg.includes('email not confirmed')) {
    return 'لم يتم تأكيد البريد الإلكتروني بعد! يرجى فتح صندوق الوارد والضغط على رابط التفعيل أولاً.';
  }

  if (
    lowerCode === 'weak_password' ||
    lowerCode === 'auth/weak-password' ||
    lowerMsg.includes('password should be at least')
  ) {
    return 'كلمة المرور ضعيفة جداً. يرجى استخدام 6 أحرف على الأقل.';
  }

  if (
    lowerCode === 'same_password' ||
    lowerMsg.includes('new password should be different')
  ) {
    return 'يجب أن تكون كلمة المرور الجديدة مختلفة عن كلمة المرور الحالية.';
  }

  if (
    lowerCode === 'over_email_send_rate_limit' ||
    lowerCode === 'over_request_rate_limit' ||
    lowerCode === 'auth/too-many-requests' ||
    lowerMsg.includes('rate limit') ||
    lowerMsg.includes('for security purposes, you can only request this after')
  ) {
    return 'تم إرسال عدة طلبات خلال فترة قصيرة. يرجى الانتظار دقيقة واحدة ثم المحاولة مجدداً.';
  }

  if (
    lowerCode === 'validation_failed' ||
    lowerCode === 'auth/invalid-email' ||
    lowerMsg.includes('unable to validate email address')
  ) {
    return 'صيغة البريد الإلكتروني غير صحيحة.';
  }

  if (
    lowerCode === 'provider_disabled' ||
    lowerMsg.includes('provider is not enabled') ||
    lowerMsg.includes('unsupported provider')
  ) {
    return 'مزود تسجيل الدخول هذا غير مفعّل حالياً في إعدادات Supabase Authentication.';
  }

  if (
    lowerCode === 'auth/network-request-failed' ||
    lowerMsg.includes('failed to fetch') ||
    lowerMsg.includes('networkerror') ||
    lowerMsg.includes('network request failed')
  ) {
    return 'فشل الاتصال بخدمة المصادقة. يرجى التحقق من اتصالك بالإنترنت.';
  }

  return safeRawMessage || fallback;
}

interface AppContextType {
  currentUser: UserAccount | null;
  setCurrentUser: (user: UserAccount | null) => void;
  isAdmin: boolean;
  isStaffOrAdmin: boolean;
  hasStaffPermission: (perm: StaffPermissionKey) => boolean;
  users: UserAccount[];
  cards: TestCard[];
  reviews: UserReview[];
  notifications: NotificationItem[];
  myNotifications: NotificationItem[];
  localToasts: NotificationItem[];
  dismissLocalToast: (id: string) => void;
  unreadCount: number;

  // Sound & Modals
  soundEnabled: boolean;
  toggleSound: () => void;
  isAuthModalOpen: boolean;
  setIsAuthModalOpen: (open: boolean) => void;
  authStep: 'login' | 'register' | 'verify' | 'profile' | 'forgot_password' | 'reset_password';
  setAuthStep: (step: 'login' | 'register' | 'verify' | 'profile' | 'forgot_password' | 'reset_password') => void;
  pendingRegisterEmail: string;
  authFeedback: { type: 'info' | 'success' | 'warning' | 'error'; message: string } | null;
  setAuthFeedback: (
    feedback: { type: 'info' | 'success' | 'warning' | 'error'; message: string } | null
  ) => void;

  isCreateTestModalOpen: boolean;
  setIsCreateTestModalOpen: (open: boolean) => void;
  openCreateTestModal: () => void;
  isNotificationsModalOpen: boolean;
  setIsNotificationsModalOpen: (open: boolean) => void;
  isAdminDashboardOpen: boolean;
  setIsAdminDashboardOpen: (open: boolean) => void;

  // Individual Star System Modals
  isWalletModalOpen: boolean;
  setIsWalletModalOpen: (open: boolean) => void;
  isTestingWorkspaceOpen: boolean;
  setIsTestingWorkspaceOpen: (open: boolean) => void;
  selectedTaskIdForWorkspace: string | null;
  setSelectedTaskIdForWorkspace: (taskId: string | null) => void;
  activeWorkspaceTab: 'tester' | 'incoming';
  setActiveWorkspaceTab: (tab: 'tester' | 'incoming') => void;
  openTestingWorkspace: (options?: { tab?: 'tester' | 'incoming'; taskId?: string | null }) => void;
  isViolationsModalOpen: boolean;
  setIsViolationsModalOpen: (open: boolean) => void;

  // Individual Star System State
  starSettings: StarSystemSettings;
  wallet: UserWallet | null;
  myTasks: IndividualTestTask[];
  myProofs: IndividualProof[];
  incomingProofs: IndividualProof[];
  starTransactions: StarTransaction[];
  starTransfers: StarTransfer[];
  myViolations: UserViolation[];
  serverUtcDate: string;
  isIndividualStateLoading: boolean;

  getUserTrustProfile: (userId: string) => UserTrustProfile;
  getReviewsForUser: (userId: string) => UserReview[];

  // Actions
  refreshData: () => void;
  refreshIndividualTestingState: () => Promise<void>;
  registerUserWithEmail: (
    email: string,
    pass: string,
    name: string,
    avatarUrl?: string,
    avatarFile?: File | null
  ) => Promise<boolean>;
  loginUserWithEmail: (email: string, pass: string) => Promise<boolean>;
  resendVerificationEmail: (email?: string, pass?: string) => Promise<boolean>;
  checkEmailConfirmed: (email?: string, pass?: string) => Promise<boolean>;
  sendPasswordReset: (email: string) => Promise<boolean>;
  updatePassword: (newPassword: string) => Promise<boolean>;
  saveUserProfile: (name: string, avatarDataUrl: string) => Promise<void>;
  loginWithGoogle: () => Promise<void>;
  logout: () => Promise<void>;

  publishIndividualCard: (data: {
    appIcon: string;
    appName: string;
    groupUrl: string;
    webOptInUrl: string;
    downloadUrl: string;
    cardId?: string;
    onStageChange?: (stage: CreateCardStage) => void;
  }) => Promise<PublishIndividualCardResult>;

  startTestingApp: (cardId: string) => Promise<StartIndividualTestResult>;
  recordTaskStep: (
    taskId: string,
    step: 'google_group' | 'web_opt_in' | 'play_store_click'
  ) => Promise<IndividualTestTask>;
  submitIndividualProof: (params: {
    taskId: string;
    proofKind: 'download' | 'daily';
    storagePath: string;
    fileHash: string;
    note?: string;
  }) => Promise<IndividualProof>;
  reviewIndividualProof: (params: {
    proofId: string;
    decision: 'accepted' | 'rejected';
    rejectionReason?: string;
  }) => Promise<{ proof: IndividualProof; rewardPaid: number; commitmentBonus: number }>;

  // Admin Star Governance Actions
  adminUpdateStarSettings: (settings: StarSystemSettings) => Promise<StarSystemSettings>;
  adminGetStarDashboardState: () => Promise<AdminStarDashboardState>;
  adminUnfreezeUser: (targetUserId: string, note?: string) => Promise<UserWallet>;
  adminRestoreCard: (cardId: string, note?: string) => Promise<TestCard>;
  adminAdjustUserStars: (
    targetUserId: string,
    delta: number,
    reason: string
  ) => Promise<UserWallet>;

  findCardByLocalLinkOrCode: (linkOrCode: string) => TestCard | undefined;
  toggleCardStatus: (cardId: string) => Promise<void>;
  togglePinCard: (cardId: string) => Promise<void>;
  toggleSuspendCard: (cardId: string) => Promise<void>;
  setCardHidden: (cardId: string, isHidden: boolean) => Promise<void>;
  setCardFrame: (cardId: string, frameStyle: string, frameScope: string, frameColor: string, frameThickness: number) => Promise<void>;
  updateUserAccountStatus: (
    userId: string,
    updates: { isAdmin?: boolean; isBanned?: boolean; isRestricted?: boolean }
  ) => Promise<void>;
  updateUserGovernance: (
    userId: string,
    updates: {
      isVerifiedBadge?: boolean;
      userBadges?: string[];
      staffRole?: StaffRole;
      staffPermissions?: StaffPermissions;
    }
  ) => Promise<UserAccount | undefined>;
  deleteUserAccount: (userId: string) => Promise<void>;
  deleteTestCard: (cardId: string) => Promise<boolean>;
  updateCardDetails: (cardId: string, updates: Partial<TestCard>) => Promise<void>;
  markNotificationsRead: () => Promise<void>;
  addToast: (
    title: string,
    message: string,
    type?: 'info' | 'success' | 'warning' | 'error' | 'uninstall_warning'
  ) => void;

  // Admin-configurable announcement marquee settings
  announcementMarqueeSettings: AnnouncementMarqueeSettings;
  saveAnnouncementMarqueeSettings: (
    settings: AnnouncementMarqueeSettings
  ) => Promise<AnnouncementMarqueeSettings>;
  resetAnnouncementMarqueeSettings: () => Promise<AnnouncementMarqueeSettings>;
}

const AppContext = createContext<AppContextType | undefined>(undefined);

export const AppProvider: React.FC<{ children: React.ReactNode }> = ({ children }) => {
  const [currentUser, setCurrentUser] = useState<UserAccount | null>(null);
  const [users, setUsers] = useState<UserAccount[]>([]);
  const [cards, setCards] = useState<TestCard[]>([]);
  const [reviews, setReviews] = useState<UserReview[]>([]);
  const [notifications, setNotifications] = useState<NotificationItem[]>([]);
  const [localToasts, setLocalToasts] = useState<NotificationItem[]>([]);
  const [isPageVisible, setIsPageVisible] = useState<boolean>(() =>
    typeof document === 'undefined' ? true : !document.hidden
  );

  // Sound preference
  const [soundEnabled, setSoundEnabled] = useState<boolean>(true);

  // Modals state
  const [isAuthModalOpen, setIsAuthModalOpen] = useState<boolean>(false);
  const [authStep, setAuthStep] = useState<
    'login' | 'register' | 'verify' | 'profile' | 'forgot_password' | 'reset_password'
  >('login');
  const [pendingRegisterEmail, setPendingRegisterEmail] = useState<string>('');
  const [authFeedback, setAuthFeedback] = useState<{
    type: 'info' | 'success' | 'warning' | 'error';
    message: string;
  } | null>(null);
  const pendingCredentialsRef = useRef<{ email: string; password: string } | null>(null);

  const [isCreateTestModalOpen, setIsCreateTestModalOpen] = useState<boolean>(false);
  const [isNotificationsModalOpen, setIsNotificationsModalOpen] = useState<boolean>(false);
  const [isAdminDashboardOpen, setIsAdminDashboardOpen] = useState<boolean>(false);

  // Individual Star System Modal State
  const [isWalletModalOpen, setIsWalletModalOpen] = useState<boolean>(false);
  const [isTestingWorkspaceOpen, setIsTestingWorkspaceOpen] = useState<boolean>(false);
  const [selectedTaskIdForWorkspace, setSelectedTaskIdForWorkspace] = useState<string | null>(null);
  const [activeWorkspaceTab, setActiveWorkspaceTab] = useState<'tester' | 'incoming'>('tester');
  const [isViolationsModalOpen, setIsViolationsModalOpen] = useState<boolean>(false);

  // Individual Star System Data State
  const [starSettings, setStarSettings] = useState<StarSystemSettings>(DEFAULT_STAR_SYSTEM_SETTINGS);
  const [wallet, setWallet] = useState<UserWallet | null>(null);
  const [myTasks, setMyTasks] = useState<IndividualTestTask[]>([]);
  const [myProofs, setMyProofs] = useState<IndividualProof[]>([]);
  const [incomingProofs, setIncomingProofs] = useState<IndividualProof[]>([]);
  const [starTransactions, setStarTransactions] = useState<StarTransaction[]>([]);
  const [starTransfers, setStarTransfers] = useState<StarTransfer[]>([]);
  const [myViolations, setMyViolations] = useState<UserViolation[]>([]);
  const [serverUtcDate, setServerUtcDate] = useState<string>(() =>
    new Date().toISOString().slice(0, 10)
  );
  const [isIndividualStateLoading, setIsIndividualStateLoading] = useState<boolean>(false);

  const [announcementMarqueeSettings, setAnnouncementMarqueeSettings] =
    useState<AnnouncementMarqueeSettings>(DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS);

  const toastTimersRef = useRef<Set<ReturnType<typeof setTimeout>>>(new Set());
  const lastSubErrorAtRef = useRef<number>(0);
  const authGenRef = useRef<number>(0);
  const authListenerSeqRef = useRef<number>(0);
  const currentUserRef = useRef<UserAccount | null>(currentUser);
  currentUserRef.current = currentUser;
  const inFlightIndividualRefreshRef = useRef<Promise<void> | null>(null);
  const individualRefreshSeqRef = useRef<number>(0);

  const [isAuthReady, setIsAuthReady] = useState<boolean>(
    () => !isSupabaseConfigured
  );

  const resetIndividualStarState = useCallback(() => {
    individualRefreshSeqRef.current += 1;
    inFlightIndividualRefreshRef.current = null;
    setWallet(null);
    setMyTasks([]);
    setMyProofs([]);
    setIncomingProofs([]);
    setStarTransactions([]);
    setStarTransfers([]);
    setMyViolations([]);
    setIsIndividualStateLoading(false);
    setIsWalletModalOpen(false);
    setIsTestingWorkspaceOpen(false);
    setSelectedTaskIdForWorkspace(null);
    setActiveWorkspaceTab('tester');
    setIsViolationsModalOpen(false);
  }, []);

  useEffect(() => {
    return () => {
      toastTimersRef.current.forEach((timer) => clearTimeout(timer));
      toastTimersRef.current.clear();
    };
  }, []);

  const addToast = useCallback(
    (
      title: string,
      message: string,
      type: 'info' | 'success' | 'warning' | 'error' | 'uninstall_warning' = 'info'
    ) => {
      const toastId = `local_toast_${Date.now()}_${Math.random().toString(36).slice(2, 6)}`;
      const item: NotificationItem = {
        id: toastId,
        recipientId: currentUserRef.current?.id || 'guest',
        title,
        message,
        type,
        isRead: false,
        createdAt: new Date().toISOString(),
      };
      setLocalToasts((prev) => [item, ...prev].slice(0, 3));
      const timer = setTimeout(() => {
        toastTimersRef.current.delete(timer);
        setLocalToasts((prev) => prev.filter((t) => t.id !== toastId));
      }, 4200);
      toastTimersRef.current.add(timer);
      if (soundEnabled) {
        playNotificationChime(type === 'uninstall_warning' ? 'error' : type);
      }
    },
    [soundEnabled]
  );

  const openCreateTestModal = async () => {
    // Resolve the persisted Supabase session at click time. The React profile and
    // the auth listener can briefly be out of sync after an OAuth redirect.
    const { data: sessionData, error: sessionError } = await supabase.auth.getSession();
    if (sessionError) {
      addToast(
        'تعذر التحقق من جلسة الحساب',
        'تعذر قراءة جلسة Supabase حالياً. تحقق من الاتصال ثم أعد المحاولة.',
        'warning'
      );
      return;
    }

    const session = sessionData.session;
    const authUser = session?.user ?? null;
    setActiveSupabaseAuthSession(session);

    if (!authUser || !isSupabaseUserEmailVerified(authUser)) {
      setAuthStep('login');
      setIsAuthModalOpen(true);
      return;
    }

    let verifiedUser = currentUserRef.current;
    const needsProfileSync =
      !verifiedUser ||
      verifiedUser.id !== authUser.id ||
      !verifiedUser.isEmailVerified ||
      syncedAuthUidRef.current !== authUser.id ||
      syncedUserUidRef.current !== verifiedUser.id;

    if (needsProfileSync) {
      try {
        const syncedUser = await supabaseAuthService.syncVerifiedUser(authUser, DEFAULT_AVATAR);
        if (syncedUser.isBanned) {
          addToast('حساب محظور', 'تم حظر هذا الحساب من قِبل الإدارة.', 'error');
          return;
        }

        const authSync = await syncSupabaseRealtimeAuth({ expectedUid: authUser.id });
        if (!authSync.authenticated) {
          addToast(
            'تعذر تأكيد جلسة الحساب',
            'الجلسة موجودة لكن لم يكتمل تأكيد اتصالها بخدمات Supabase. أعد المحاولة بعد لحظات.',
            'warning'
          );
          return;
        }

        syncedAuthUidRef.current = authUser.id;
        syncedUserUidRef.current = syncedUser.id;
        clearUserPreviewCache(syncedUser.id);
        setCurrentUser(syncedUser);
        verifiedUser = syncedUser;
        void refreshIndividualTestingStateRef.current?.();
      } catch (err: unknown) {
        const message = mapAuthErrorMessage(
          err,
          'تعذر مزامنة ملف حسابك مع قاعدة البيانات. لم يتم فتح نافذة تسجيل الدخول لأن جلسة الحساب ما زالت موجودة.'
        );
        setAuthFeedback({ type: 'warning', message });
        addToast('تعذر إكمال مزامنة الحساب', message, 'warning');
        return;
      }
    }

    if (!verifiedUser || verifiedUser.id !== authUser.id || !verifiedUser.isEmailVerified) {
      addToast(
        'الحساب قيد المزامنة',
        'لم تكتمل مزامنة ملف الحساب بعد. انتظر لحظات ثم أعد الضغط على نشر التطبيق.',
        'warning'
      );
      return;
    }
    if (verifiedUser.isBanned) {
      addToast('حساب محظور', 'تم حظر حسابك من قِبل الإدارة.', 'error');
      return;
    }
    if (verifiedUser.isRestricted) {
      addToast(
        'حساب مقيد',
        'حسابك مقيد حالياً من قِبل الإدارة ولا يمكنك نشر تطبيقات جديدة.',
        'warning'
      );
      return;
    }
    if (wallet?.isFrozen) {
      addToast(
        'الحساب مجمد حالياً',
        wallet.freezeReason || 'تم تجميد حسابك بسبب تجاوز الحد الأقصى للمخالفات. تواصل مع الإدارة لفك التجميد.',
        'error'
      );
      setIsViolationsModalOpen(true);
      return;
    }
    setIsCreateTestModalOpen(true);
  };

  const openTestingWorkspace = (options?: {
    tab?: 'tester' | 'incoming';
    taskId?: string | null;
  }) => {
    if (!currentUser || !currentUser.isEmailVerified) {
      setIsAuthModalOpen(true);
      return;
    }
    if (options?.tab) {
      setActiveWorkspaceTab(options.tab);
    }
    if (options?.taskId !== undefined) {
      setSelectedTaskIdForWorkspace(options.taskId);
    }
    setIsTestingWorkspaceOpen(true);
  };

  const pendingAuthSyncUserRef = useRef<SupabaseAuthUser | null>(null);
  const authSyncRetryTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const syncedUserUidRef = useRef<string | null>(null);
  const syncedAuthUidRef = useRef<string | null>(null);
  const refreshIndividualTestingStateRef = useRef<(() => Promise<void>) | null>(null);

  const isConnectivitySyncError = (err: unknown): boolean => {
    const raw =
      err instanceof Error
        ? err.message
        : typeof err === 'object' && err !== null && 'message' in err
          ? String((err as { message?: unknown }).message || '')
          : String(err || '');
    const lower = raw.toLowerCase();
    return (
      lower.includes('failed to fetch') ||
      lower.includes('network') ||
      lower.includes('timeout') ||
      lower.includes('client is offline') ||
      lower.includes('unavailable') ||
      lower.includes('مهلة الاتصال') ||
      lower.includes('تعذر الاتصال بالخادم السحابي') ||
      lower.includes('انقطع الاتصال بالإنترنت') ||
      lower.includes('لا يوجد اتصال بالإنترنت')
    );
  };

  // 1. Initialize native Supabase Auth listener & sync verified account in public.users
  useEffect(() => {
    if (!isSupabaseConfigured) {
      setCurrentUser(null);
      setIsAuthReady(true);
      return;
    }

    let cancelled = false;
    let initialSessionHandled = false;

    if (typeof window !== 'undefined') {
      const searchParams = new URLSearchParams(window.location.search);
      const hashStr = window.location.hash.startsWith('#')
        ? window.location.hash.slice(1)
        : window.location.hash;
      const hashParams = new URLSearchParams(hashStr);
      const oauthError =
        searchParams.get('error_description') ||
        hashParams.get('error_description') ||
        searchParams.get('error') ||
        hashParams.get('error');

      if (oauthError) {
        const cleanErr = sanitizeDiagnosticText(oauthError);
        setAuthFeedback({
          type: 'error',
          message: `تعذر إتمام المصادقة عبر Google أو رابط التحقق: ${cleanErr}`,
        });
        setAuthStep('login');
        setIsAuthModalOpen(true);
        addToast('تعذر إتمام تسجيل الدخول', cleanErr, 'error');
        window.history.replaceState({}, document.title, window.location.pathname);
      } else if (searchParams.get('auth_flow') === 'recovery') {
        setAuthStep('reset_password');
        setIsAuthModalOpen(true);
      }
    }

    const mapAndSyncSupabaseUser = async (authUser: SupabaseAuthUser, gen: number) => {
      const synced = await supabaseAuthService.syncVerifiedUser(authUser, DEFAULT_AVATAR);
      if (cancelled || gen !== authGenRef.current) return;

      if (synced.isBanned) {
        clearUserPreviewCache(authUser.id);
        pendingAuthSyncUserRef.current = null;
        syncedAuthUidRef.current = null;
        syncedUserUidRef.current = null;
        clearResolvedSessionIdentity();
        supabaseData.resetClientSessionState();
        resetIndividualStarState();
        clearSignedUrlCache();
        clearAppImageCaches();
        await syncSupabaseRealtimeAuth({ clear: true });
        await supabaseAuthService.logout();
        if (cancelled || gen !== authGenRef.current) return;
        setCurrentUser(null);
        setNotifications([]);
        setAuthFeedback({
          type: 'error',
          message: 'تم حظر هذا الحساب من قِبل الإدارة ولا يمكنه الوصول إلى المنصة.',
        });
        return;
      }

      const resolvedEmail = (authUser.email || synced.email || '').trim().toLowerCase();
      pendingAuthSyncUserRef.current = null;
      const finalUser: UserAccount = {
        ...synced,
        email: synced.email || resolvedEmail,
      };
      clearUserPreviewCache(finalUser.id);
      syncedAuthUidRef.current = authUser.id;
      syncedUserUidRef.current = finalUser.id;
      // The verified profile RPC has completed. Do not make the first visible
      // authenticated render wait for the Realtime WebSocket handshake.
      setCurrentUser((prev) => (isSameUserAccount(prev, finalUser) ? prev : finalUser));
      setAuthFeedback((prev) => (prev?.type === 'warning' ? null : prev));
      void syncSupabaseRealtimeAuth({ expectedUid: authUser.id })
        .then((authSync) => {
          if (cancelled || gen !== authGenRef.current || !authSync.authenticated) return;
          void refreshIndividualTestingStateRef.current?.();
          const canFetchAllAdminCards = Boolean(
            finalUser.isEmailVerified &&
              !finalUser.isBanned &&
              (finalUser.isAdmin || finalUser.staffPermissions?.manage_cards)
          );
          void supabaseData
            .fetchAllCards({ preferAdminRpc: canFetchAllAdminCards })
            .then((cardsList) => {
              if (!cancelled && gen === authGenRef.current) {
                setCards(cardsList);
              }
            })
            .catch(() => {});
        })
        .catch(() => {});
    };

    const runSyncWithRecovery = async (
      authUser: SupabaseAuthUser,
      gen: number,
      allowDelayedRetry = true
    ) => {
      if (cancelled || gen !== authGenRef.current) return;
      try {
        await mapAndSyncSupabaseUser(authUser, gen);
      } catch (err: unknown) {
        if (cancelled || gen !== authGenRef.current) return;
        const msg = mapAuthErrorMessage(err, 'تعذر مزامنة بيانات حسابك مع الخادم.');

        if (isIdentityConflictError(err)) {
          clearUserPreviewCache(authUser.id);
          pendingAuthSyncUserRef.current = null;
          syncedAuthUidRef.current = null;
          syncedUserUidRef.current = null;
          clearResolvedSessionIdentity();
          supabaseData.resetClientSessionState();
          resetIndividualStarState();
          clearSignedUrlCache();
          clearAppImageCaches();
          await syncSupabaseRealtimeAuth({ clear: true });
          if (cancelled || gen !== authGenRef.current) return;
          await supabaseAuthService.logout().catch(() => {});
          setCurrentUser(null);
          setNotifications([]);
          setAuthFeedback({ type: 'error', message: msg });
          setAuthStep('login');
          setIsAuthModalOpen(true);
          addToast('تعارض في هوية الحساب', msg, 'error');
          return;
        }

        if (isConnectivitySyncError(err)) {
          pendingAuthSyncUserRef.current = authUser;
          console.warn('Auth listener transient connectivity sync warning:', err);
          setCurrentUser((prev) =>
            prev && (prev.id === authUser.id || syncedAuthUidRef.current === authUser.id) ? prev : null
          );
          setAuthFeedback({ type: 'warning', message: msg });
          addToast('تعذر الاتصال مؤقتاً', msg, 'warning');
          if (
            allowDelayedRetry &&
            (typeof navigator === 'undefined' || navigator.onLine !== false) &&
            !authSyncRetryTimerRef.current
          ) {
            authSyncRetryTimerRef.current = setTimeout(() => {
              authSyncRetryTimerRef.current = null;
              const pending = pendingAuthSyncUserRef.current;
              if (
                !cancelled &&
                gen === authGenRef.current &&
                pending &&
                getCurrentAuthUid() === pending.id
              ) {
                void runSyncWithRecovery(pending, gen, false);
              }
            }, 4000);
          }
          return;
        }

        clearUserPreviewCache(authUser.id);
        pendingAuthSyncUserRef.current = null;
        syncedAuthUidRef.current = null;
        syncedUserUidRef.current = null;
        resetIndividualStarState();
        await syncSupabaseRealtimeAuth({ clear: true });
        if (err instanceof AuthSyncDiagnosticError && err.stage === 'supabase_auth') {
          await supabaseAuthService.logout().catch(() => {});
        }
        if (cancelled || gen !== authGenRef.current) return;
        setCurrentUser(null);
        console.warn('Auth listener sync error:', err);
        setAuthFeedback({ type: 'error', message: msg });
        addToast('خطأ في مزامنة الحساب', msg, 'error');
      } finally {
        if (!cancelled && gen === authGenRef.current) {
          setIsAuthReady(true);
        }
      }
    };

    const handleSessionEvent = async (event: string, session: Session | null) => {
      if (cancelled) return;
      initialSessionHandled = true;
      setActiveSupabaseAuthSession(session);

      if (event === 'PASSWORD_RECOVERY') {
        setAuthFeedback({
          type: 'info',
          message: 'أدخل كلمة المرور الجديدة لتأمين حسابك وإتمام الاستعادة.',
        });
        setAuthStep('reset_password');
        setIsAuthModalOpen(true);
        setIsAuthReady(true);
        if (typeof window !== 'undefined' && window.location.search.includes('code=')) {
          window.history.replaceState({}, document.title, window.location.pathname);
        }
        if (!session?.user || !isSupabaseUserEmailVerified(session.user)) {
          return;
        }
      }

      const authUser = session?.user ?? null;

      if (!authUser) {
        const listenerSeq = ++authListenerSeqRef.current;
        const hadPriorUserSession = Boolean(
          currentUserRef.current || pendingAuthSyncUserRef.current || authGenRef.current > 0
        );
        clearUserPreviewCache(
          currentUserRef.current?.id || pendingAuthSyncUserRef.current?.id || null
        );
        pendingAuthSyncUserRef.current = null;
        syncedAuthUidRef.current = null;
        syncedUserUidRef.current = null;

        if (!hadPriorUserSession) {
          clearResolvedSessionIdentity();
          setIsAuthReady(true);
          return;
        }

        const gen = ++authGenRef.current;
        clearResolvedSessionIdentity();
        supabaseData.resetClientSessionState();
        resetIndividualStarState();
        clearSignedUrlCache();
        clearAppImageCaches();
        await syncSupabaseRealtimeAuth({ clear: true });
        if (!cancelled && gen === authGenRef.current && listenerSeq === authListenerSeqRef.current) {
          setCurrentUser(null);
          setNotifications([]);
          setIsAuthReady(true);
        }
        return;
      }

      if (!isSupabaseUserEmailVerified(authUser)) {
        const listenerSeq = ++authListenerSeqRef.current;
        const gen = ++authGenRef.current;
        clearUserPreviewCache(authUser.id);
        pendingAuthSyncUserRef.current = null;
        syncedAuthUidRef.current = null;
        syncedUserUidRef.current = null;
        clearResolvedSessionIdentity();
        supabaseData.resetClientSessionState();
        resetIndividualStarState();
        clearSignedUrlCache();
        clearAppImageCaches();
        await syncSupabaseRealtimeAuth({ clear: true });
        if (!cancelled && gen === authGenRef.current && listenerSeq === authListenerSeqRef.current) {
          setCurrentUser(null);
          setNotifications([]);
          setIsAuthReady(true);
        }
        return;
      }

      if (event === 'TOKEN_REFRESHED' && syncedAuthUidRef.current === authUser.id) {
        const genAtStart = authGenRef.current;
        const res = await syncSupabaseRealtimeAuth({ expectedUid: authUser.id });
        if (
          !cancelled &&
          genAtStart === authGenRef.current &&
          res.authenticated &&
          syncedAuthUidRef.current === authUser.id
        ) {
          const targetProfileId =
            getEffectiveSessionUserId(authUser.id) || currentUserRef.current?.id || authUser.id;
          void supabaseData
            .getUserProfile(targetProfileId)
            .then((fresh) => {
              if (!fresh || cancelled || genAtStart !== authGenRef.current) return;
              clearUserPreviewCache(fresh.id);
              setCurrentUser((prev) => {
                if (!prev || prev.id !== fresh.id) return prev;
                const mergedEmail = fresh.email || prev.email;
                const nextUser = { ...fresh, email: mergedEmail };
                return isSameUserAccount(prev, nextUser) ? prev : nextUser;
              });
            })
            .catch((err) => {
              console.warn('Token refresh profile sync warning:', err);
            });
        }
        return;
      }

      if (
        typeof window !== 'undefined' &&
        (event === 'SIGNED_IN' || event === 'INITIAL_SESSION') &&
        window.location.search.includes('code=')
      ) {
        window.history.replaceState({}, document.title, window.location.pathname);
      }

      const listenerSeq = ++authListenerSeqRef.current;
      const gen = ++authGenRef.current;
      const prevSyncedAuthUid = syncedAuthUidRef.current;
      const prevUserId = currentUserRef.current?.id || null;
      const isDifferentAuthUser = Boolean(
        (prevSyncedAuthUid && prevSyncedAuthUid !== authUser.id) ||
          (prevUserId && !hasResolvedSessionIdentityFor(authUser.id) && prevUserId !== authUser.id)
      );
      syncedAuthUidRef.current = null;
      syncedUserUidRef.current = null;
      if (isDifferentAuthUser) {
        clearUserPreviewCache(prevUserId || prevSyncedAuthUid);
        clearResolvedSessionIdentity();
        supabaseData.resetClientSessionState();
        resetIndividualStarState();
        clearSignedUrlCache();
        clearAppImageCaches();
        setNotifications([]);
        setIsAdminDashboardOpen(false);
        void syncSupabaseRealtimeAuth({ clear: true });
        setCurrentUser(null);
      } else if (
        currentUserRef.current &&
        currentUserRef.current.id !== authUser.id &&
        getEffectiveSessionUserId(authUser.id) !== currentUserRef.current.id
      ) {
        setCurrentUser(null);
      }

      if (cancelled || gen !== authGenRef.current || listenerSeq !== authListenerSeqRef.current) {
        return;
      }

      void runSyncWithRecovery(authUser, gen, true);
    };

    const { data: authSub } = supabase.auth.onAuthStateChange((event, session) => {
      void handleSessionEvent(event, session);
    });

    void supabase.auth.getSession().then(({ data }) => {
      if (!cancelled && !initialSessionHandled) {
        void handleSessionEvent('INITIAL_SESSION', data?.session ?? null);
      }
    });

    const handleOnlineResync = () => {
      if (cancelled) return;
      const pending = pendingAuthSyncUserRef.current;
      if (pending && isSupabaseUserEmailVerified(pending)) {
        void runSyncWithRecovery(pending, authGenRef.current, false);
        return;
      }
      void supabase.auth.getSession().then(({ data }) => {
        const s = data?.session ?? null;
        setActiveSupabaseAuthSession(s);
        if (!cancelled && s?.user && isSupabaseUserEmailVerified(s.user) && !syncedAuthUidRef.current) {
          void runSyncWithRecovery(s.user, authGenRef.current, false);
        }
      });
    };

    if (typeof window !== 'undefined') {
      window.addEventListener('online', handleOnlineResync);
    }

    return () => {
      cancelled = true;
      authSub.subscription.unsubscribe();
      if (authSyncRetryTimerRef.current) {
        clearTimeout(authSyncRetryTimerRef.current);
        authSyncRetryTimerRef.current = null;
      }
      if (typeof window !== 'undefined') {
        window.removeEventListener('online', handleOnlineResync);
      }
    };
  }, [addToast, resetIndividualStarState]);

  const reportSubscriptionError = useCallback(
    (err: Error) => {
      const now = Date.now();
      if (now - lastSubErrorAtRef.current < 30000) return;
      lastSubErrorAtRef.current = now;
      addToast('تنبيه المزامنة', err.message, 'warning');
    },
    [addToast]
  );

  // Fetch public Star System Settings & Announcement Marquee Settings on boot
  useEffect(() => {
    let active = true;
    void supabaseData
      .getStarSystemSettings()
      .then((settings) => {
        if (active) setStarSettings(settings);
      })
      .catch(() => {});

    void supabaseData
      .getAnnouncementMarqueeSettings()
      .then((marqueeSettings) => {
        if (active) setAnnouncementMarqueeSettings(marqueeSettings);
      })
      .catch(() => {});

    const unsubMarquee = supabaseData.subscribeToAnnouncementMarqueeSettings(
      (marqueeSettings) => {
        if (active) setAnnouncementMarqueeSettings(marqueeSettings);
      }
    );

    return () => {
      active = false;
      unsubMarquee();
    };
  }, []);

  // 2. Realtime Cards & Reviews Listeners
  const preferAdminCardsRpc = Boolean(
    currentUser?.isEmailVerified &&
      !currentUser?.isBanned &&
      (currentUser?.isAdmin || currentUser?.staffPermissions?.manage_cards)
  );
  useEffect(() => {
    if (!isPageVisible) return;

    const unsubCards = supabaseData.subscribeToCards(
      (cardsList) => setCards(cardsList),
      reportSubscriptionError,
      { preferAdminRpc: preferAdminCardsRpc }
    );

    const unsubReviews = supabaseData.subscribeToReviews(
      (revsList) => setReviews(revsList),
      reportSubscriptionError
    );

    return () => {
      unsubCards();
      unsubReviews();
    };
  }, [isPageVisible, currentUser?.id, currentUser?.isEmailVerified, preferAdminCardsRpc, reportSubscriptionError]);

  // Page Visibility API & Network Online/Offline awareness
  useEffect(() => {
    if (typeof document === 'undefined') return;
    const handleVisibilityChange = () => {
      setIsPageVisible(!document.hidden);
    };
    const handleOffline = () => {
      addToast(
        'انقطع الاتصال بالإنترنت',
        'تعمل المنصة بدون إنترنت حالياً ولن تُحفظ التغييرات السحابية حتى يعود الاتصال.',
        'warning'
      );
    };
    const handleOnline = () => {
      addToast(
        'تمت استعادة الاتصال',
        'عاد الاتصال بالإنترنت، جاري تحديث البيانات تلقائياً.',
        'success'
      );
      setIsPageVisible(!document.hidden);
    };
    document.addEventListener('visibilitychange', handleVisibilityChange);
    window.addEventListener('offline', handleOffline);
    window.addEventListener('online', handleOnline);
    return () => {
      document.removeEventListener('visibilitychange', handleVisibilityChange);
      window.removeEventListener('offline', handleOffline);
      window.removeEventListener('online', handleOnline);
    };
  }, [addToast]);

  // 3. User-Specific Account Notifications & Individual Star State Realtime Sync
  const currentUserId = currentUser?.id;
  const isCurrentUserVerified = Boolean(currentUser?.isEmailVerified);

  const refreshIndividualTestingState = useCallback(async () => {
    const uid = currentUserRef.current?.id;
    if (!uid || !currentUserRef.current?.isEmailVerified || currentUserRef.current?.isBanned) {
      return;
    }
    const activeAuthUid = getCurrentAuthUid();
    if (
      !activeAuthUid ||
      !isCurrentAuthEmailVerified() ||
      syncedAuthUidRef.current !== activeAuthUid ||
      syncedUserUidRef.current !== uid
    ) {
      return;
    }
    if (inFlightIndividualRefreshRef.current) {
      return inFlightIndividualRefreshRef.current;
    }

    const mySeq = ++individualRefreshSeqRef.current;
    const authGenAtStart = authGenRef.current;

    let run: Promise<void> | null = null;
    run = (async () => {
      setIsIndividualStateLoading((prev) => (wallet ? prev : true));
      try {
        const state = await supabaseData.getMyIndividualTestingState();
        if (
          mySeq !== individualRefreshSeqRef.current ||
          authGenAtStart !== authGenRef.current ||
          currentUserRef.current?.id !== uid
        ) {
          return;
        }
        setStarSettings(state.settings);
        setWallet(state.wallet);
        setMyTasks(state.tasks);
        setMyProofs(state.myProofs);
        setIncomingProofs(state.incomingProofs);
        setStarTransactions(state.transactions);
        setStarTransfers(state.transfers);
        setMyViolations(state.violations);
        setServerUtcDate(state.serverUtcDate);
      } catch (err) {
        if (mySeq === individualRefreshSeqRef.current) {
          console.warn('[TestHub Star Sync] refreshIndividualTestingState warning:', err);
        }
      } finally {
        if (mySeq === individualRefreshSeqRef.current) {
          setIsIndividualStateLoading(false);
        }
        if (inFlightIndividualRefreshRef.current === run) {
          inFlightIndividualRefreshRef.current = null;
        }
      }
    })();

    inFlightIndividualRefreshRef.current = run;
    return run;
  }, [wallet]);

  refreshIndividualTestingStateRef.current = refreshIndividualTestingState;

  useEffect(() => {
    if (!currentUserId) {
      setNotifications([]);
      supabaseData.resetClientSessionState();
      resetIndividualStarState();
      return;
    }

    if (!isPageVisible) {
      return;
    }

    const unsubNotifs = supabaseData.subscribeToNotifications(
      currentUserId,
      (notifsList) => setNotifications(notifsList),
      reportSubscriptionError
    );

    return () => {
      unsubNotifs();
    };
  }, [currentUserId, isPageVisible, reportSubscriptionError, resetIndividualStarState]);

  useEffect(() => {
    if (
      !isAuthReady ||
      !currentUserId ||
      !isCurrentUserVerified ||
      currentUser?.isBanned ||
      !isPageVisible
    ) {
      return;
    }

    void refreshIndividualTestingState();
    const unsubStar = supabaseData.subscribeToIndividualStarUpdates(currentUserId, () => {
      void refreshIndividualTestingState();
    });

    return () => {
      unsubStar();
    };
  }, [
    isAuthReady,
    currentUserId,
    isCurrentUserVerified,
    currentUser?.isBanned,
    isPageVisible,
    refreshIndividualTestingState,
  ]);

  // 3-bis. Keep currentUser's authoritative DB role & status live-synced from public.users
  useEffect(() => {
    if (!currentUserId || !isCurrentUserVerified || !isPageVisible) {
      return;
    }

    let cancelled = false;
    const unsubSelfProfile = supabaseData.subscribeToCurrentUserProfile(
      currentUserId,
      (freshUser) => {
        if (cancelled) return;
        if (freshUser.isBanned) {
          clearUserPreviewCache(currentUserId);
          void (async () => {
            syncedAuthUidRef.current = null;
            syncedUserUidRef.current = null;
            clearResolvedSessionIdentity();
            supabaseData.resetClientSessionState();
            resetIndividualStarState();
            clearSignedUrlCache();
            clearAppImageCaches();
            await syncSupabaseRealtimeAuth({ clear: true });
            await supabaseAuthService.logout();
            if (cancelled) return;
            setCurrentUser(null);
            setNotifications([]);
            setIsAdminDashboardOpen(false);
            setAuthFeedback({
              type: 'error',
              message: 'تم حظر هذا الحساب من قِبل الإدارة ولا يمكنه الوصول إلى المنصة.',
            });
          })();
          return;
        }

        clearUserPreviewCache(currentUserId);

        setCurrentUser((prev) => {
          if (!prev || prev.id !== freshUser.id) return prev;
          const mergedEmail = freshUser.email || prev.email;
          const nextUser = {
            ...freshUser,
            email: mergedEmail,
          };
          return isSameUserAccount(prev, nextUser) ? prev : nextUser;
        });
      }
    );

    return () => {
      cancelled = true;
      unsubSelfProfile();
    };
  }, [currentUserId, isCurrentUserVerified, isPageVisible, resetIndividualStarState]);

  // 4. Centralized Admin & Staff Authorization + Users Subscription
  const isAdmin = useMemo(
    () => Boolean(currentUser?.isAdmin && currentUser?.isEmailVerified && !currentUser?.isBanned),
    [currentUser?.isAdmin, currentUser?.isEmailVerified, currentUser?.isBanned]
  );

  const isStaffOrAdmin = useMemo(() => {
    if (isAdmin) return true;
    return Boolean(
      currentUser?.isEmailVerified &&
        !currentUser?.isBanned &&
        !currentUser?.isRestricted &&
        (currentUser?.staffRole === 'supervisor' || currentUser?.staffRole === 'moderator')
    );
  }, [
    isAdmin,
    currentUser?.isEmailVerified,
    currentUser?.isBanned,
    currentUser?.isRestricted,
    currentUser?.staffRole,
  ]);

  const hasStaffPermission = useCallback(
    (perm: StaffPermissionKey): boolean => {
      if (isAdmin) return true;
      if (
        !currentUser?.isEmailVerified ||
        currentUser?.isBanned ||
        currentUser?.isRestricted
      ) {
        return false;
      }
      const role = currentUser?.staffRole;
      if (!role || role === 'user') return false;
      return currentUser?.staffPermissions?.[perm] === true;
    },
    [
      isAdmin,
      currentUser?.isEmailVerified,
      currentUser?.isBanned,
      currentUser?.isRestricted,
      currentUser?.staffRole,
      currentUser?.staffPermissions,
    ]
  );

  const canFetchUsersList = Boolean(
    isAdmin ||
      hasStaffPermission('view_users') ||
      hasStaffPermission('moderate_users') ||
      hasStaffPermission('grant_badges')
  );

  useEffect(() => {
    if (!canFetchUsersList) {
      setUsers([]);
      return;
    }
    if (!isPageVisible) return;
    const unsubUsers = supabaseAuthService.subscribeToUsers(
      (usersList) => setUsers(usersList),
      reportSubscriptionError
    );
    return () => {
      unsubUsers();
    };
  }, [canFetchUsersList, isPageVisible, reportSubscriptionError]);

  const canManageCardsAdmin = isAdmin || hasStaffPermission('manage_cards');

  useEffect(() => {
    if (!isAdminDashboardOpen) return;
    let active = true;

    if (canManageCardsAdmin) {
      supabaseData
        .fetchAllCards({ preferAdminRpc: true })
        .then((cardsList) => {
          if (active) setCards(cardsList);
        })
        .catch((err) => {
          if (active) console.warn('Admin cards refresh warning:', err);
        });
    }

    if (canFetchUsersList) {
      supabaseAuthService
        .fetchAllUsers()
        .then((usersList) => {
          if (active) setUsers(usersList);
        })
        .catch((err) => {
          if (active) {
            addToast(
              'تعذر تحميل الحسابات',
              mapAuthErrorMessage(err, 'فشل جلب قائمة المستخدمين.'),
              'error'
            );
          }
        });
    }

    if (isAdmin || hasStaffPermission('manage_ui')) {
      void supabaseData
        .getAnnouncementMarqueeSettings()
        .then((marqueeSettings) => {
          if (active) setAnnouncementMarqueeSettings(marqueeSettings);
        })
        .catch(() => {});
    }

    return () => {
      active = false;
    };
  }, [isAdminDashboardOpen, canFetchUsersList, canManageCardsAdmin, isAdmin, hasStaffPermission, addToast]);

  const toggleSound = () => {
    setSoundEnabled((prev) => !prev);
  };

  const dismissLocalToast = (id: string) => {
    setLocalToasts((prev) => prev.filter((t) => t.id !== id));
  };

  // Auth Operations
  const registerUserWithEmail = async (
    email: string,
    pass: string,
    name: string,
    avatarUrl?: string,
    avatarFile?: File | null
  ): Promise<boolean> => {
    try {
      setAuthFeedback(null);
      const res = await supabaseAuthService.registerWithEmail({
        email,
        password: pass,
        name,
        avatarUrl,
        avatarFile,
      });

      if (res.status === 'verified') {
        const activeUid = getCurrentAuthUid() || res.user.id;
        syncedAuthUidRef.current = activeUid;
        syncedUserUidRef.current = res.user.id;
        await syncSupabaseRealtimeAuth({ expectedUid: activeUid });
        setCurrentUser(res.user);
        setIsAuthModalOpen(false);
        void refreshIndividualTestingState();
        addToast('تم إنشاء الحساب بنجاح', `أهلاً بك يا ${res.user.name}!`, 'success');
        return true;
      }

      const verifyMessage =
        'تم إنشاء الحساب بنجاح! لقد أرسلنا رسالة تحقق إلى بريدك الإلكتروني، يرجى فتح صندوق الوارد (أو مجلد الرسائل غير المرغوب فيها Spam) والضغط على رابط التفعيل لتنشيط حسابك والدخول';

      const registeredEmail = res.email || email;

      pendingCredentialsRef.current = { email, password: pass };
      setPendingRegisterEmail(registeredEmail);
      setAuthFeedback({ type: 'success', message: verifyMessage });
      setAuthStep('verify');
      setIsAuthModalOpen(true);

      addToast('تحقق من بريدك الإلكتروني', verifyMessage, 'success');
      return true;
    } catch (err: unknown) {
      const msg = mapAuthErrorMessage(err, 'تعذر إنشاء الحساب');
      const { code, message: rawMsg } = getErrorInfo(err);
      const isAlreadyExists =
        code === 'user_already_exists' ||
        code === 'email_exists' ||
        rawMsg.toLowerCase().includes('already registered');
      setAuthFeedback({
        type: isAlreadyExists ? 'warning' : 'error',
        message: msg,
      });
      if (isAlreadyExists) {
        addToast('البريد مسجل مسبقاً', msg, 'warning');
      } else {
        addToast('خطأ في التسجيل', msg, 'error');
      }
      return false;
    }
  };

  const loginUserWithEmail = async (email: string, pass: string): Promise<boolean> => {
    const effectivePassword =
      pass ||
      (pendingCredentialsRef.current?.email === email ? pendingCredentialsRef.current.password : '');

    if (!effectivePassword) {
      const missingPassMsg = 'يرجى إدخال كلمة المرور للمتابعة والتحقق من تفعيل البريد.';
      setAuthFeedback({ type: 'warning', message: missingPassMsg });
      addToast('كلمة المرور مطلوبة', missingPassMsg, 'warning');
      return false;
    }

    try {
      setAuthFeedback(null);
      const res = await supabaseAuthService.loginWithEmail({
        email,
        password: effectivePassword,
        defaultAvatar: DEFAULT_AVATAR,
      });

      if (res.status === 'verification_required') {
        const unverifiedMessage =
          'لم يتم الضغط على رابط التفعيل المرسل إلى بريدك الإلكتروني بعد! يرجى فتح صندوق الوارد أو مجلد الرسائل غير المرغوب فيها (Spam) والضغط على رابط التفعيل أولاً ثم المحاولة مجدداً.';
        pendingCredentialsRef.current = { email, password: effectivePassword };
        setPendingRegisterEmail(res.email);
        setAuthFeedback({ type: 'warning', message: unverifiedMessage });
        setAuthStep('verify');
        setIsAuthModalOpen(true);
        addToast('لم يتم تفعيل البريد بعد', unverifiedMessage, 'warning');
        return false;
      }

      if (res.user.isBanned) {
        clearUserPreviewCache(res.user.id);
        await supabaseAuthService.logout();
        setCurrentUser(null);
        const bannedMsg = 'تم حظر هذا الحساب من قِبل الإدارة. لا يمكنك تسجيل الدخول.';
        setAuthFeedback({ type: 'error', message: bannedMsg });
        addToast('حساب محظور', bannedMsg, 'error');
        return false;
      }

      const resolvedEmail = res.user.email || getCurrentAuthEmail() || email;
      const finalUser: UserAccount = {
        ...res.user,
        email: resolvedEmail,
      };

      pendingCredentialsRef.current = null;
      setPendingRegisterEmail('');
      setAuthFeedback(null);
      clearUserPreviewCache(finalUser.id);
      const activeAuthUid = getCurrentAuthUid() || finalUser.id;
      syncedAuthUidRef.current = getCurrentAuthUid();
      syncedUserUidRef.current = finalUser.id;
      // Profile synchronization is authoritative; Realtime setup and the
      // welcome notification are background work and must not delay login UI.
      void syncSupabaseRealtimeAuth({ expectedUid: activeAuthUid }).catch((syncErr) => {
        console.warn('Login Realtime sync warning:', syncErr);
      });
      setCurrentUser(finalUser);
      setIsAuthModalOpen(false);
      void refreshIndividualTestingState();
      void supabaseData
        .addNotification({
          recipientId: finalUser.id,
          title: 'تسجيل الدخول',
          message: `أهلاً بعودتك يا ${finalUser.name}!`,
          type: 'success',
          playSound: soundEnabled,
        })
        .catch((notifErr) => {
          console.warn('Login notification warning:', notifErr);
        });
      return true;
    } catch (err: unknown) {
      const msg = mapAuthErrorMessage(err, 'البريد أو كلمة المرور غير صحيحة.');
      if (isIdentityConflictError(err)) {
        syncedAuthUidRef.current = null;
        syncedUserUidRef.current = null;
        clearResolvedSessionIdentity();
        supabaseData.resetClientSessionState();
        resetIndividualStarState();
        clearSignedUrlCache();
        clearAppImageCaches();
        await syncSupabaseRealtimeAuth({ clear: true });
        await supabaseAuthService.logout().catch(() => {});
        setCurrentUser(null);
        setAuthFeedback({ type: 'error', message: msg });
        setAuthStep('login');
        setIsAuthModalOpen(true);
        addToast('تعارض في هوية الحساب', msg, 'error');
        return false;
      }
      setAuthFeedback({ type: 'error', message: msg });
      addToast('خطأ في تسجيل الدخول', msg, 'error');
      return false;
    }
  };

  const resendVerificationEmail = async (
    emailArg?: string,
    _passArg?: string
  ): Promise<boolean> => {
    const targetEmail = (
      emailArg ||
      pendingCredentialsRef.current?.email ||
      pendingRegisterEmail ||
      ''
    ).trim();

    try {
      const res = await supabaseAuthService.resendVerificationEmail({
        email: targetEmail || undefined,
        defaultAvatar: DEFAULT_AVATAR,
      });

      if (res.status === 'already_verified' && res.user) {
        const resolvedEmail = res.user.email || getCurrentAuthEmail() || targetEmail;
        const finalUser: UserAccount = {
          ...res.user,
          email: resolvedEmail,
        };
        pendingCredentialsRef.current = null;
        setPendingRegisterEmail('');
        setAuthFeedback(null);
        clearUserPreviewCache(finalUser.id);
        const activeAuthUid = getCurrentAuthUid() || finalUser.id;
        syncedAuthUidRef.current = getCurrentAuthUid();
        syncedUserUidRef.current = finalUser.id;
        await syncSupabaseRealtimeAuth({ expectedUid: activeAuthUid });
        setCurrentUser(finalUser);
        setIsAuthModalOpen(false);
        void refreshIndividualTestingState();
        try {
          await supabaseData.addNotification({
            recipientId: finalUser.id,
            title: 'تم تفعيل الحساب بنجاح',
            message: `أهلاً بك يا ${finalUser.name}! تم التحقق من بريدك وتسجيل الدخول.`,
            type: 'success',
            playSound: soundEnabled,
          });
        } catch (notifErr) {
          console.warn('Verify notification warning:', notifErr);
        }
        return true;
      }

      if (res.status === 'sent') {
        const msg = `تم إعادة إرسال رسالة التحقق إلى (${res.email}) بنجاح! يرجى فتح صندوق الوارد أو Spam والضغط على رابط التفعيل.`;
        setAuthFeedback({ type: 'success', message: msg });
        addToast('تم إعادة إرسال رسالة التحقق', msg, 'success');
        return true;
      }

      const needEmailMsg = 'يرجى إدخال البريد الإلكتروني لإعادة إرسال رسالة التحقق.';
      setAuthFeedback({ type: 'warning', message: needEmailMsg });
      addToast('تنبيه', needEmailMsg, 'warning');
      return false;
    } catch (err: unknown) {
      const msg = mapAuthErrorMessage(err, 'تعذر إعادة إرسال رسالة التحقق حالياً.');
      if (isIdentityConflictError(err)) {
        syncedAuthUidRef.current = null;
        syncedUserUidRef.current = null;
        clearResolvedSessionIdentity();
        supabaseData.resetClientSessionState();
        resetIndividualStarState();
        clearSignedUrlCache();
        clearAppImageCaches();
        await syncSupabaseRealtimeAuth({ clear: true });
        await supabaseAuthService.logout().catch(() => {});
        setCurrentUser(null);
        setAuthFeedback({ type: 'error', message: msg });
        setAuthStep('login');
        setIsAuthModalOpen(true);
        addToast('تعارض في هوية الحساب', msg, 'error');
        return false;
      }
      setAuthFeedback({ type: 'error', message: msg });
      addToast('خطأ في الإرسال', msg, 'error');
      return false;
    }
  };

  const checkEmailConfirmed = async (emailArg?: string, passArg?: string): Promise<boolean> => {
    try {
      setAuthFeedback(null);
      const res = await supabaseAuthService.checkConfirmedSessionAndSync({
        defaultAvatar: DEFAULT_AVATAR,
      });

      if (res?.status === 'verified') {
        const activeAuthUid = getCurrentAuthUid() || res.user.id;
        syncedAuthUidRef.current = getCurrentAuthUid();
        syncedUserUidRef.current = res.user.id;
        await syncSupabaseRealtimeAuth({ expectedUid: activeAuthUid });
        pendingCredentialsRef.current = null;
        setPendingRegisterEmail('');
        setCurrentUser(res.user);
        setIsAuthModalOpen(false);
        void refreshIndividualTestingState();
        addToast('تم تفعيل الحساب بنجاح', `أهلاً بك يا ${res.user.name}!`, 'success');
        return true;
      }

      const targetEmail = (
        emailArg ||
        pendingCredentialsRef.current?.email ||
        pendingRegisterEmail ||
        ''
      ).trim();
      const targetPassword = passArg || pendingCredentialsRef.current?.password || '';
      if (targetEmail && targetPassword) {
        return await loginUserWithEmail(targetEmail, targetPassword);
      }

      const msg =
        'إذا ضغطت على رابط التفعيل من البريد الإلكتروني، يمكنك تسجيل الدخول الآن بالبريد وكلمة المرور.';
      setAuthFeedback({ type: 'info', message: msg });
      addToast('تحقق من البريد', msg, 'info');
      return false;
    } catch (err: unknown) {
      const msg = mapAuthErrorMessage(err, 'تعذر التحقق من حالة تفعيل البريد الإلكتروني.');
      if (isIdentityConflictError(err)) {
        syncedAuthUidRef.current = null;
        syncedUserUidRef.current = null;
        clearResolvedSessionIdentity();
        supabaseData.resetClientSessionState();
        resetIndividualStarState();
        clearSignedUrlCache();
        clearAppImageCaches();
        await syncSupabaseRealtimeAuth({ clear: true });
        await supabaseAuthService.logout().catch(() => {});
        setCurrentUser(null);
        setAuthFeedback({ type: 'error', message: msg });
        setAuthStep('login');
        setIsAuthModalOpen(true);
        addToast('تعارض في هوية الحساب', msg, 'error');
        return false;
      }
      setAuthFeedback({ type: 'error', message: msg });
      addToast('خطأ في التحقق', msg, 'error');
      return false;
    }
  };

  const sendPasswordReset = async (email: string): Promise<boolean> => {
    try {
      await supabaseAuthService.sendPasswordReset(email);
      addToast(
        'استعادة كلمة المرور',
        'تم إرسال رابط إعادة تعيين كلمة المرور إلى بريدك الإلكتروني.',
        'success'
      );
      return true;
    } catch (err: unknown) {
      const msg = mapAuthErrorMessage(err, 'تعذر إرسال رابط الاستعادة');
      setAuthFeedback({ type: 'error', message: msg });
      addToast('خطأ', msg, 'error');
      return false;
    }
  };

  const updatePassword = async (newPassword: string): Promise<boolean> => {
    try {
      setAuthFeedback(null);
      await supabaseAuthService.updatePassword(newPassword);
      const { data } = await supabase.auth.getSession();
      if (data?.session?.user && isSupabaseUserEmailVerified(data.session.user)) {
        setActiveSupabaseAuthSession(data.session);
        const synced = await supabaseAuthService.syncVerifiedUser(
          data.session.user,
          DEFAULT_AVATAR
        );
        syncedAuthUidRef.current = data.session.user.id;
        syncedUserUidRef.current = synced.id;
        await syncSupabaseRealtimeAuth({ expectedUid: data.session.user.id });
        setCurrentUser(synced);
        void refreshIndividualTestingState();
      }
      setIsAuthModalOpen(false);
      setAuthStep('login');
      addToast('تم تحديث كلمة المرور', 'تم تعيين كلمة المرور الجديدة بنجاح!', 'success');
      return true;
    } catch (err: unknown) {
      const msg = mapAuthErrorMessage(err, 'تعذر تحديث كلمة المرور الجديدة.');
      setAuthFeedback({ type: 'error', message: msg });
      addToast('خطأ في تحديث كلمة المرور', msg, 'error');
      return false;
    }
  };

  const saveUserProfile = async (name: string, avatarDataUrl: string) => {
    if (!currentUser) return;
    try {
      const safeAvatar =
        avatarDataUrl && !avatarDataUrl.startsWith('blob:')
          ? avatarDataUrl
          : currentUser.avatarUrl || DEFAULT_AVATAR;
      const safeHttpPhoto = getSafeHttpAvatar(safeAvatar);

      if (getCurrentAuthUid()) {
        await supabase.auth
          .updateUser({
            data: {
              full_name: name,
              name,
              ...(safeHttpPhoto ? { avatar_url: safeHttpPhoto } : {}),
            },
          })
          .catch((err) => {
            console.warn('Auth metadata update warning:', err);
          });
      }

      const updatedUser = await supabaseAuthService.updateUserProfile(
        currentUser.id,
        name,
        safeAvatar,
        currentUser.email
      );
      const finalUser: UserAccount = {
        ...updatedUser,
        email: updatedUser.email || currentUser.email,
      };
      clearUserPreviewCache(finalUser.id);
      setCurrentUser((prev) => (prev && prev.id === finalUser.id ? finalUser : prev));
      setUsers((prev) => prev.map((u) => (u.id === finalUser.id ? finalUser : u)));
      setCards((prev) =>
        prev.map((c) =>
          c.ownerId === finalUser.id
            ? { ...c, ownerName: finalUser.name, ownerAvatar: finalUser.avatarUrl }
            : c
        )
      );
      setIsAuthModalOpen(false);
      addToast('تم تحديث الملف الشخصي', 'تم حفظ بياناتك وصورتك بنجاح!', 'success');
    } catch (err: unknown) {
      addToast(
        'خطأ',
        mapAuthErrorMessage(err, formatSupabaseError(err, 'تعذر حفظ البيانات')),
        'error'
      );
      throw err;
    }
  };

  const loginWithGoogle = async () => {
    try {
      setAuthFeedback(null);
      await supabaseAuthService.loginWithGoogle();
    } catch (err: unknown) {
      const msg = mapAuthErrorMessage(err, 'فشل بدء تسجيل الدخول عبر Google');
      setAuthFeedback({ type: 'error', message: msg });
      addToast('خطأ في Google Login', msg, 'error');
    }
  };

  const logout = async () => {
    const uidToClear = currentUser?.id || getCurrentAuthUid() || null;
    clearUserPreviewCache(uidToClear);
    clearUserPreviewCache();
    authGenRef.current += 1;
    authListenerSeqRef.current += 1;
    syncedAuthUidRef.current = null;
    syncedUserUidRef.current = null;
    try {
      await syncSupabaseRealtimeAuth({ clear: true });
      await supabaseAuthService.logout();
    } catch (err) {
      console.warn('Logout warning:', err);
    } finally {
      clearResolvedSessionIdentity();
      supabaseData.resetClientSessionState();
      resetIndividualStarState();
      clearSignedUrlCache();
      clearAppImageCaches();
      pendingCredentialsRef.current = null;
      setPendingRegisterEmail('');
      setAuthFeedback(null);
      setNotifications([]);
      setIsAdminDashboardOpen(false);
      setIsNotificationsModalOpen(false);
      setCurrentUser(null);
      addToast('تسجيل الخروج', 'تم تسجيل الخروج بنجاح.', 'info');
    }
  };

  // ==========================================================================
  // Individual Star-Based App Testing Actions
  // ==========================================================================

  const publishIndividualCard = async (data: {
    appIcon: string;
    appName: string;
    groupUrl: string;
    webOptInUrl: string;
    downloadUrl: string;
    cardId?: string;
    onStageChange?: (stage: CreateCardStage) => void;
  }): Promise<PublishIndividualCardResult> => {
    const startMs = Date.now();
    if (!currentUser || !currentUser.isEmailVerified) {
      setIsAuthModalOpen(true);
      throw new CreateCardDiagnosticException({
        category: 'auth_expired',
        stage: 'validation',
        stageLabel: CREATE_CARD_STAGE_LABELS.validation,
        userMessage: 'يجب تسجيل الدخول وتفعيل البريد الإلكتروني أولاً قبل نشر أي تطبيق.',
        technicalReason: 'Current Supabase Auth user is missing or email is unverified.',
        recommendedAction: 'أكمل تسجيل الدخول وتفعيل البريد الإلكتروني ثم اضغط إعادة المحاولة الآمنة.',
        errorCode: 'AUTH_REQUIRED',
        timestamp: new Date().toISOString(),
        durationMs: Date.now() - startMs,
      });
    }
    const activeAuthUid = getCurrentAuthUid();
    if (
      !activeAuthUid ||
      syncedAuthUidRef.current !== activeAuthUid ||
      syncedUserUidRef.current !== currentUser.id
    ) {
      setIsAuthModalOpen(true);
      throw new CreateCardDiagnosticException({
        category: 'identity_conflict',
        stage: 'validation',
        stageLabel: CREATE_CARD_STAGE_LABELS.validation,
        userMessage:
          'تعذر التحقق من تطابق هوية الحساب مع قاعدة البيانات. يرجى تسجيل الدخول بالحساب الصحيح وإتمام المزامنة قبل نشر التطبيق.',
        technicalReason: `Identity sync mismatch (currentUser=${currentUser.id}, authUid=${activeAuthUid}, syncedAuthUid=${syncedAuthUidRef.current}, syncedUid=${syncedUserUidRef.current})`,
        recommendedAction: 'أعد تسجيل الدخول بالحساب الأصلي المرتبط ببريدك ثم أعد المحاولة.',
        errorCode: 'IDENTITY_SYNC_REQUIRED',
        timestamp: new Date().toISOString(),
        durationMs: Date.now() - startMs,
      });
    }
    if (currentUser.isBanned) {
      await logout();
      throw new CreateCardDiagnosticException({
        category: 'rls_denied',
        stage: 'validation',
        stageLabel: CREATE_CARD_STAGE_LABELS.validation,
        userMessage: 'تم حظر حسابك من قِبل الإدارة ولا يمكنك نشر التطبيقات.',
        technicalReason: 'User account is marked as banned.',
        recommendedAction: 'تواصل مع إدارة المنصة لمراجعة حالة الحساب.',
        errorCode: 'ACCOUNT_BANNED',
        timestamp: new Date().toISOString(),
        durationMs: Date.now() - startMs,
      });
    }
    if (currentUser.isRestricted) {
      throw new CreateCardDiagnosticException({
        category: 'rls_denied',
        stage: 'validation',
        stageLabel: CREATE_CARD_STAGE_LABELS.validation,
        userMessage: 'حسابك مقيد حالياً من قِبل الإدارة. لا يمكنك نشر تطبيقات جديدة.',
        technicalReason: 'User account is marked as restricted.',
        recommendedAction: 'تواصل مع إدارة المنصة لرفع التقييد قبل المحاولة مرة أخرى.',
        errorCode: 'ACCOUNT_RESTRICTED',
        timestamp: new Date().toISOString(),
        durationMs: Date.now() - startMs,
      });
    }
    if (wallet?.isFrozen) {
      throw new CreateCardDiagnosticException({
        category: 'account_frozen',
        stage: 'validation',
        stageLabel: CREATE_CARD_STAGE_LABELS.validation,
        userMessage:
          wallet.freezeReason ||
          'تم تجميد حسابك مؤقتاً بسبب تجاوز الحد الأقصى للمخالفات. لا يمكنك نشر تطبيقات جديدة.',
        technicalReason: 'User wallet is frozen (is_frozen = true).',
        recommendedAction: 'راجع سجل المخالفات وتواصل مع الإدارة لفك التجميد.',
        errorCode: 'ACCOUNT_FROZEN',
        timestamp: new Date().toISOString(),
        durationMs: Date.now() - startMs,
      });
    }

    const result = await supabaseData.publishIndividualCard({
      cardId: data.cardId,
      appIcon: data.appIcon,
      appName: data.appName,
      groupUrl: data.groupUrl,
      webOptInUrl: data.webOptInUrl,
      downloadUrl: data.downloadUrl,
      onStageChange: data.onStageChange,
    });

    setCards((prev) => [result.card, ...prev.filter((c) => c.id !== result.card.id)]);
    setWallet(result.wallet);
    void refreshIndividualTestingState();

    data.onStageChange?.('completed');
    if (soundEnabled) playNotificationChime('success');
    return result;
  };

  const startTestingApp = async (cardId: string): Promise<StartIndividualTestResult> => {
    if (!currentUser || !currentUser.isEmailVerified) {
      const msg = !currentUser
        ? 'يرجى تسجيل الدخول بحسابك أولاً لبدء اختبار التطبيق.'
        : 'يرجى تفعيل بريدك الإلكتروني أولاً قبل بدء اختبار التطبيق.';
      setAuthFeedback({ type: 'info', message: msg });
      if (currentUser && !currentUser.isEmailVerified) {
        setAuthStep('verify');
      }
      setIsAuthModalOpen(true);
      addToast('تسجيل الدخول مطلوب', msg, 'info');
      return {
        started: false,
        message: msg,
      };
    }
    const activeAuthUid = getCurrentAuthUid();
    if (
      !activeAuthUid ||
      syncedAuthUidRef.current !== activeAuthUid ||
      syncedUserUidRef.current !== currentUser.id
    ) {
      const msg =
        'لم تكتمل مزامنة هوية حسابك مع قاعدة البيانات بعد. يرجى الانتظار لحظة أو إعادة تسجيل الدخول.';
      addToast('جاري التحقق من الهوية', msg, 'warning');
      return { started: false, message: msg };
    }
    if (currentUser.isBanned || currentUser.isRestricted) {
      const msg = currentUser.isBanned
        ? 'تم حظر حسابك ولا يمكنك المشاركة في الاختبارات.'
        : 'حسابك مقيد حالياً ولا يمكنك بدء اختبارات جديدة.';
      addToast('إجراء غير متاح', msg, 'warning');
      return { started: false, message: msg };
    }
    if (wallet?.isFrozen) {
      const msg =
        wallet.freezeReason ||
        'حسابك مجمد حالياً بسبب تجاوز الحد الأقصى للمخالفات. تواصل مع الإدارة لفك التجميد.';
      addToast('الحساب مجمد', msg, 'error');
      setIsViolationsModalOpen(true);
      return { started: false, message: msg };
    }

    let res: StartIndividualTestResult;
    try {
      res = await supabaseData.startIndividualTestTask(cardId);
    } catch (err: unknown) {
      const msg = formatSupabaseError(
        err,
        'تعذر بدء مهمة الاختبار على هذا التطبيق. يرجى المحاولة مجدداً.'
      );
      addToast('تعذر بدء الاختبار', msg, 'error');
      return { started: false, message: msg };
    }

    if (!res.started && res.insufficientBalance) {
      void supabaseData
        .fetchAllCards({ preferAdminRpc: preferAdminCardsRpc })
        .then(setCards)
        .catch(() => {});
      addToast(
        'البطاقة غير متاحة حالياً',
        res.message ||
          'رصيد صاحب التطبيق غير كافٍ لحجز النجوم المطلوبة، أصبحت البطاقة غير متاحة مؤقتاً.',
        'warning'
      );
      return res;
    }

    if (!res.started || !res.task) {
      const msg = res.message || 'تعذر بدء مهمة الاختبار في الوقت الحالي.';
      addToast('تعذر بدء الاختبار', msg, 'warning');
      return { ...res, message: msg };
    }

    const matchingCard = cards.find((c) => c.id === cardId);
    const hydratedTask: IndividualTestTask = {
      ...res.task,
      appName: res.task.appName || matchingCard?.appName,
      appIconUrl: res.task.appIconUrl || matchingCard?.appIcon,
      groupUrl: res.task.groupUrl || matchingCard?.groupUrl,
      webOptInUrl: res.task.webOptInUrl || matchingCard?.webOptInUrl,
      downloadUrl: res.task.downloadUrl || matchingCard?.downloadUrl,
      packageName: res.task.packageName || matchingCard?.packageName,
      ownerName: res.task.ownerName || matchingCard?.ownerName,
      ownerAvatar: res.task.ownerAvatar || matchingCard?.ownerAvatar,
      cardStatus: res.task.cardStatus || matchingCard?.status,
    };

    setMyTasks((prev) => [hydratedTask, ...prev.filter((t) => t.id !== hydratedTask.id)]);
    setSelectedTaskIdForWorkspace(hydratedTask.id);
    setActiveWorkspaceTab('tester');
    setIsTestingWorkspaceOpen(true);

    try {
      await refreshIndividualTestingState();
    } catch (refreshErr) {
      console.warn('[TestHub Star Sync] refresh after startTestingApp warning:', refreshErr);
    }

    void supabaseData
      .fetchAllCards({ preferAdminRpc: preferAdminCardsRpc })
      .then(setCards)
      .catch(() => {});
    if (soundEnabled) playNotificationChime('success');
    addToast(
      res.alreadyExists ? 'متابعة مهمة الاختبار' : 'بدأت مهمة الاختبار بنجاح ⭐',
      res.alreadyExists
        ? `تم فتح مهمة اختبار (${hydratedTask.appName || 'التطبيق'}) لمتابعة الخطوات والإثباتات.`
        : `تم حجز ${hydratedTask.reservedStarsTotal} نجمة من رصيد صاحب التطبيق لحماية مكافأتك خلال ${hydratedTask.targetDays} يوماً.`,
      'success'
    );

    return {
      ...res,
      task: hydratedTask,
    };
  };

  const recordTaskStep = async (
    taskId: string,
    step: 'google_group' | 'web_opt_in' | 'play_store_click'
  ): Promise<IndividualTestTask> => {
    const updated = await supabaseData.recordIndividualTaskStep(taskId, step);
    const matchingCard = cards.find((c) => c.id === updated.cardId);
    setMyTasks((prev) =>
      prev.map((t) =>
        t.id === updated.id
          ? {
              ...t,
              ...updated,
              appName: updated.appName || t.appName || matchingCard?.appName,
              appIconUrl: updated.appIconUrl || t.appIconUrl || matchingCard?.appIcon,
              groupUrl: updated.groupUrl || t.groupUrl || matchingCard?.groupUrl,
              webOptInUrl: updated.webOptInUrl || t.webOptInUrl || matchingCard?.webOptInUrl,
              downloadUrl: updated.downloadUrl || t.downloadUrl || matchingCard?.downloadUrl,
              packageName: updated.packageName || t.packageName || matchingCard?.packageName,
              ownerName: updated.ownerName || t.ownerName || matchingCard?.ownerName,
              ownerAvatar: updated.ownerAvatar || t.ownerAvatar || matchingCard?.ownerAvatar,
              cardStatus: updated.cardStatus || t.cardStatus || matchingCard?.status,
            }
          : t
      )
    );
    const stepLabels: Record<typeof step, string> = {
      google_group: 'تم تأكيد الانضمام إلى Google Group بنجاح.',
      web_opt_in: 'تم تأكيد التسجيل كمختبر على الويب بنجاح.',
      play_store_click: 'تم تسجيل الانتقال إلى متجر Google Play بنجاح.',
    };
    addToast('تم توثيق الخطوة ✓', stepLabels[step], 'success');
    return updated;
  };

  const submitIndividualProof = async (params: {
    taskId: string;
    proofKind: 'download' | 'daily';
    storagePath: string;
    fileHash: string;
    note?: string;
  }): Promise<IndividualProof> => {
    if (!currentUser || !currentUser.isEmailVerified) {
      setIsAuthModalOpen(true);
      throw new Error('يرجى تسجيل الدخول بحساب مفعّل أولاً.');
    }
    const activeAuthUid = getCurrentAuthUid();
    if (
      !activeAuthUid ||
      syncedAuthUidRef.current !== activeAuthUid ||
      syncedUserUidRef.current !== currentUser.id
    ) {
      throw new Error('لم تكتمل مزامنة هوية الحساب مع قاعدة البيانات بعد. يرجى إعادة المحاولة.');
    }
    const submitted = await supabaseData.submitIndividualProof(params);
    await refreshIndividualTestingState();
    void supabaseData
      .fetchAllCards({ preferAdminRpc: preferAdminCardsRpc })
      .then(setCards)
      .catch(() => {});
    if (soundEnabled) playNotificationChime('success');
    addToast(
      params.proofKind === 'download'
        ? 'تم إرسال إثبات التنزيل ⭐'
        : 'تم إرسال الإثبات اليومي ⭐',
      submitted.attemptNumber > 1
        ? `تمت إعادة رفع الإثبات (محاولة رقم ${submitted.attemptNumber}) وبانتظار مراجعة صاحب التطبيق.`
        : 'تم حفظ الإثبات وبانتظار مراجعة صاحب التطبيق أو الإدارة لتحويل النجوم إلى محفظتك.',
      'success'
    );
    return submitted;
  };

  const reviewIndividualProof = async (params: {
    proofId: string;
    decision: 'accepted' | 'rejected';
    rejectionReason?: string;
  }): Promise<{ proof: IndividualProof; rewardPaid: number; commitmentBonus: number }> => {
    if (params.decision === 'rejected' && !params.rejectionReason?.trim()) {
      throw new Error('سبب الرفض إجباري ويجب توضيحه للمختبر عند رفض الإثبات.');
    }
    const res = await supabaseData.reviewIndividualProof(params);
    await refreshIndividualTestingState();
    void supabaseData
      .fetchAllCards({ preferAdminRpc: preferAdminCardsRpc })
      .then(setCards)
      .catch(() => {});

    if (params.decision === 'accepted') {
      const bonusMsg =
        res.commitmentBonus > 0
          ? ` + مكافأة إتمام الالتزام (+${res.commitmentBonus}⭐)`
          : '';
      addToast(
        'تم اعتماد الإثبات وتحويل النجوم ⭐',
        `تم تحويل +${res.rewardPaid} نجمة من الحجز المؤقت إلى محفظة المختبر${bonusMsg}.`,
        'success'
      );
    } else {
      addToast(
        'تم رفض الإثبات وإشعار المختبر 🔁',
        'وصل سبب الرفض للمختبر ليتمكن من رفع لقطة شاشة جديدة صحيحة.',
        'warning'
      );
    }
    return res;
  };

  // Admin Star Governance Wrappers
  const adminUpdateStarSettings = async (
    settings: StarSystemSettings
  ): Promise<StarSystemSettings> => {
    if (!isAdmin) {
      throw new Error('تعديل إعدادات نظام النجوم متاح للأدمن الأعلى فقط.');
    }
    const saved = await supabaseData.adminUpdateStarSystemSettings(settings);
    setStarSettings(saved);
    addToast('تم حفظ إعدادات النجوم ⭐', 'تم تحديث جميع قواعد النجوم والغرامات والمكافآت.', 'success');
    return saved;
  };

  const adminGetStarDashboardState = async (): Promise<AdminStarDashboardState> => {
    if (!isAdmin) {
      throw new Error('لوحة إدارة النجوم متاحة للأدمن الأعلى فقط.');
    }
    return supabaseData.adminGetStarDashboardState();
  };

  const adminUnfreezeUser = async (targetUserId: string, note?: string): Promise<UserWallet> => {
    if (!isAdmin) {
      throw new Error('فك تجميد الحسابات متاح للأدمن الأعلى فقط.');
    }
    const updatedWallet = await supabaseData.adminUnfreezeUser(targetUserId, note);
    if (targetUserId === currentUser?.id) {
      setWallet(updatedWallet);
    }
    await refreshIndividualTestingState();
    addToast('تم فك تجميد الحساب ✓', 'تم تفعيل المحفظة والحساب بنجاح وتوثيق الإجراء في السجل.', 'success');
    return updatedWallet;
  };

  const adminRestoreCard = async (cardId: string, note?: string): Promise<TestCard> => {
    if (!isAdmin) {
      throw new Error('استعادة البطاقات المحذوفة متاحة للأدمن الأعلى فقط.');
    }
    const restored = await supabaseData.adminRestoreCard(cardId, note);
    setCards((prev) => [restored, ...prev.filter((c) => c.id !== restored.id)]);
    addToast('تمت استعادة البطاقة ✓', `تمت استعادة بطاقة (${restored.appName}) بنجاح.`, 'success');
    return restored;
  };

  const adminAdjustUserStars = async (
    targetUserId: string,
    delta: number,
    reason: string
  ): Promise<UserWallet> => {
    if (!isAdmin) {
      throw new Error('تعديل أرصدة النجوم متاح للأدمن الأعلى فقط.');
    }
    const updatedWallet = await supabaseData.adminAdjustUserStars(targetUserId, delta, reason);
    if (targetUserId === currentUser?.id) {
      setWallet(updatedWallet);
    }
    await refreshIndividualTestingState();
    addToast(
      'تم تحديث رصيد النجوم ⭐',
      `تم تعديل الرصيد بمقدار (${delta >= 0 ? `+${delta}` : delta}) نجمة بنجاح.`,
      'success'
    );
    return updatedWallet;
  };


  const findCardByLocalLinkOrCode = (linkOrCode: string): TestCard | undefined => {
    if (!linkOrCode) return undefined;
    const clean = linkOrCode.trim().toLowerCase();
    return cards.find(
      (c) =>
        c.id.toLowerCase() === clean ||
        (c.localCode && c.localCode.toLowerCase() === clean) ||
        clean.includes(c.id.toLowerCase())
    );
  };

  const toggleCardStatus = async (cardId: string) => {
    const card = cards.find((c) => c.id === cardId);
    if (!card) return;
    const nextPaused = !card.isPaused;
    try {
      await supabaseData.updateCard(cardId, { isPaused: nextPaused });
      setCards((prev) =>
        prev.map((c) => (c.id === cardId ? { ...c, isPaused: nextPaused } : c))
      );
      addToast(
        nextPaused ? 'تم إيقاف الحملة مؤقتاً ⏸️' : 'تم استئناف الحملة 🟢',
        nextPaused
          ? `تم إيقاف استقبال المختبرين لتطبيق (${card.appName}).`
          : `تم إعادة تفعيل واستئناف حملة اختبار (${card.appName}).`,
        'info'
      );
    } catch (err) {
      addToast('فشل تحديث حالة الحملة', formatSupabaseError(err, 'تعذر تحديث حالة البطاقة.'), 'error');
    }
  };

  const updateCardDetails = async (cardId: string, updates: Partial<TestCard>) => {
    const card = cards.find((item) => item.id === cardId);
    if (!card || (!isAdmin && card.ownerId !== currentUser?.id)) {
      throw new Error('لا يمكنك تعديل بطاقة لا تملكها.');
    }
    const safeUpdates: Partial<TestCard> = {
      appName: updates.appName,
      appIcon: updates.appIcon,
      groupUrl: updates.groupUrl,
      webOptInUrl: updates.webOptInUrl,
      downloadUrl: updates.downloadUrl,
      packageName: updates.packageName,
    };
    try {
      await supabaseData.updateCard(cardId, safeUpdates);
      setCards((prev) => prev.map((item) => item.id === cardId ? { ...item, ...safeUpdates } : item));
      addToast('تم تحديث البطاقة', 'تم حفظ بيانات البطاقة بنجاح.', 'success');
    } catch (err) {
      addToast('تعذر تعديل البطاقة', formatSupabaseError(err, 'فشل حفظ تعديلات البطاقة.'), 'error');
      throw err;
    }
  };

  const deleteTestCard = async (cardId: string): Promise<boolean> => {
    try {
      await supabaseData.deleteCardWithCascade(cardId);
      setCards((prev) => prev.filter((c) => c.id !== cardId));
      void refreshIndividualTestingState();
      addToast(
        'تم حذف التطبيق بنجاح',
        'تم حذف التطبيق وجميع مهام الاختبار والإثباتات المرتبطة به وإعادة أي نجوم محجوزة لم تنتهِ.',
        'success'
      );
      return true;
    } catch (err: unknown) {
      console.error('Delete card error:', err);
      const { message: directMessage } = getErrorInfo(err);
      const formattedMessage =
        directMessage &&
        (directMessage.includes('CALLER_') ||
          directMessage.includes('Origin') ||
          directMessage.includes('Forbidden') ||
          directMessage.includes('admin-sync-action'))
          ? directMessage
          : formatSupabaseError(err, 'حدث خطأ أثناء محاولة حذف التطبيق.');
      addToast('فشل حذف التطبيق', formattedMessage, 'error');
      return false;
    }
  };

  const togglePinCard = async (cardId: string) => {
    if (!isAdmin && !hasStaffPermission('manage_cards')) return;
    const card = cards.find((c) => c.id === cardId);
    if (!card) return;
    const nextPinned = !card.isPinned;
    try {
      await supabaseData.updateCard(cardId, { isPinned: nextPinned });
      setCards((prev) =>
        prev.map((c) => (c.id === cardId ? { ...c, isPinned: nextPinned } : c))
      );
      addToast(
        nextPinned ? 'تم تثبيت التطبيق في الأعلى 📌' : 'تم إلغاء تثبيت التطبيق',
        nextPinned
          ? `تم تثبيت تطبيق (${card.appName}) في أعلى قائمة التطبيقات.`
          : `تم إلغاء تثبيت تطبيق (${card.appName}).`,
        'success'
      );
    } catch (err) {
      addToast('فشل تثبيت التطبيق', formatSupabaseError(err, 'تعذر تحديث حالة التثبيت.'), 'error');
    }
  };

  const toggleSuspendCard = async (cardId: string) => {
    if (!isAdmin && !hasStaffPermission('manage_cards')) return;
    const card = cards.find((c) => c.id === cardId);
    if (!card) return;
    const nextSuspended = !card.isSuspended;
    try {
      await supabaseData.updateCard(cardId, { isSuspended: nextSuspended });
      setCards((prev) =>
        prev.map((c) =>
          c.id === cardId
            ? {
                ...c,
                isSuspended: nextSuspended,
                status: nextSuspended ? 'suspended' : 'available',
              }
            : c
        )
      );
      try {
        await supabaseData.addNotification({
          recipientId: card.ownerId,
          title: nextSuspended ? 'تم تعليق ظهور التطبيق مؤقتاً' : 'تم إعادة تفعيل ظهور التطبيق',
          message: nextSuspended
            ? `قامت الإدارة بإيقاف ظهور تطبيق (${card.appName}) مؤقتاً للمراجعة.`
            : `قامت الإدارة بإعادة إظهار تطبيق (${card.appName}) للجميع.`,
          type: nextSuspended ? 'warning' : 'success',
        });
      } catch (notifErr) {
        console.warn('Suspend card notification warning:', notifErr);
      }
      addToast(
        nextSuspended ? 'تم إيقاف ظهور التطبيق مؤقتاً' : 'تم إعادة إظهار التطبيق',
        nextSuspended
          ? `تم إخفاء تطبيق (${card.appName}) مؤقتاً عن المستخدمين.`
          : `تم إعادة إظهار تطبيق (${card.appName}) في المنصة.`,
        nextSuspended ? 'warning' : 'success'
      );
    } catch (err) {
      addToast('فشل تعليق التطبيق', formatSupabaseError(err, 'تعذر تحديث حالة التطبيق.'), 'error');
    }
  };

  const setCardHidden = async (cardId: string, isHidden: boolean) => {
    if (!isAdmin && !hasStaffPermission('manage_cards')) {
      addToast('صلاحية غير متاحة', 'إخفاء البطاقات متاح للإدارة فقط.', 'warning');
      return;
    }
    const card = cards.find((item) => item.id === cardId);
    if (!card) return;
    try {
      await supabaseData.setCardHidden(cardId, isHidden);
      setCards((prev) =>
        prev.map((item) => item.id === cardId ? { ...item, isHidden } : item)
      );
      addToast(
        isHidden ? 'تم إخفاء البطاقة' : 'تم إظهار البطاقة',
        isHidden
          ? `لن تظهر بطاقة (${card.appName}) للمستخدمين، مع الاحتفاظ ببياناتها وسجلها المالي.`
          : `عادت بطاقة (${card.appName}) للظهور للمستخدمين.`,
        isHidden ? 'warning' : 'success'
      );
    } catch (err) {
      addToast('تعذر تغيير ظهور البطاقة', formatSupabaseError(err, 'فشل تحديث حالة الظهور.'), 'error');
      throw err;
    }
  };

  const setCardFrame = async (cardId: string, frameStyle: string, frameScope: string, frameColor: string, frameThickness: number) => {
    if (!isAdmin && !hasStaffPermission('manage_cards')) {
      addToast('صلاحية غير متاحة', 'تغيير إطارات البطاقات متاح للإدارة فقط.', 'warning');
      return;
    }
    try {
      await supabaseData.setCardFrame(cardId, frameStyle, frameScope, frameColor, frameThickness);
      setCards((prev) => prev.map((item) => item.id === cardId
        ? { ...item, frameStyle: frameStyle as TestCard['frameStyle'], frameScope: frameScope as TestCard['frameScope'], frameColor, frameThickness }
        : item));
      addToast('تم تحديث إطار البطاقة', 'تم تطبيق الإطار وحفظه لجميع المستخدمين.', 'success');
    } catch (err) {
      addToast('تعذر تطبيق الإطار', formatSupabaseError(err, 'فشل حفظ إطار البطاقة.'), 'error');
      throw err;
    }
  };

  const updateUserAccountStatus = async (
    userId: string,
    updates: { isAdmin?: boolean; isBanned?: boolean; isRestricted?: boolean }
  ) => {
    if (updates.isAdmin !== undefined && !isAdmin) return;
    if (!isAdmin && !hasStaffPermission('moderate_users')) return;
    try {
      await supabaseAuthService.updateUserModeration(userId, updates);
      setUsers((prev) => prev.map((u) => (u.id === userId ? { ...u, ...updates } : u)));
      if (userId === currentUser?.id) {
        setCurrentUser((prev) => (prev ? { ...prev, ...updates } : null));
      }
      try {
        if (updates.isBanned !== undefined) {
          await supabaseData.addNotification({
            recipientId: userId,
            title: updates.isBanned ? 'تم حظر الحساب' : 'تم رفع الحظر عن الحساب',
            message: updates.isBanned
              ? 'تم حظر حسابك من قِبل الإدارة.'
              : 'تم رفع الحظر عن حسابك ويمكنك الآن استخدام المنصة.',
            type: updates.isBanned ? 'error' : 'success',
          });
        } else if (updates.isRestricted !== undefined) {
          await supabaseData.addNotification({
            recipientId: userId,
            title: updates.isRestricted ? 'تم تقييد الحساب مؤقتاً' : 'تم فك تقييد الحساب',
            message: updates.isRestricted
              ? 'تم تقييد حسابك من قِبل الإدارة، لا يمكنك نشر تطبيقات أو بدء اختبارات جديدة.'
              : 'تم رفع التقييد عن حسابك بنجاح.',
            type: updates.isRestricted ? 'warning' : 'success',
          });
        }
      } catch (notifErr) {
        console.warn('Moderation notification warning:', notifErr);
      }
      addToast(
        'تم تحديث صلاحيات/حالة الحساب',
        'تم حفظ التعديلات الإدارية على الحساب بنجاح.',
        'success'
      );
    } catch (err) {
      addToast(
        'فشل تحديث الحساب',
        mapAuthErrorMessage(err, 'تعذر حفظ التعديلات الإدارية.'),
        'error'
      );
    }
  };

  const updateUserGovernance = async (
    userId: string,
    updates: {
      isVerifiedBadge?: boolean;
      userBadges?: string[];
      staffRole?: StaffRole;
      staffPermissions?: StaffPermissions;
    }
  ): Promise<UserAccount | undefined> => {
    const wantsStaffChange =
      updates.staffRole !== undefined || updates.staffPermissions !== undefined;
    const wantsBadgeChange =
      updates.isVerifiedBadge !== undefined || updates.userBadges !== undefined;

    if (wantsStaffChange && !isAdmin) {
      addToast('صلاحية غير متاحة', 'تعيين المراقبين والمشرفين متاح للأدمن الأعلى فقط.', 'warning');
      return undefined;
    }
    if (wantsBadgeChange && !isAdmin && !hasStaffPermission('grant_badges')) {
      addToast('صلاحية غير متاحة', 'لا تملك صلاحية منح الأوسمة أو التوثيق.', 'warning');
      return undefined;
    }

    const sanitizedUpdates: {
      isVerifiedBadge?: boolean;
      userBadges?: string[];
      staffRole?: StaffRole;
      staffPermissions?: StaffPermissions;
    } = {};

    if (isAdmin || hasStaffPermission('grant_badges')) {
      if (updates.isVerifiedBadge !== undefined) {
        sanitizedUpdates.isVerifiedBadge = updates.isVerifiedBadge;
      }
      if (updates.userBadges !== undefined) {
        sanitizedUpdates.userBadges = updates.userBadges;
      }
    }
    if (isAdmin) {
      if (updates.staffRole !== undefined) {
        sanitizedUpdates.staffRole = updates.staffRole;
      }
      if (updates.staffPermissions !== undefined) {
        sanitizedUpdates.staffPermissions = updates.staffPermissions;
      }
    }

    try {
      const updatedUser = await supabaseData.updateUserGovernance(userId, sanitizedUpdates);
      setUsers((prev) => {
        const exists = prev.some((u) => u.id === userId);
        return exists
          ? prev.map((u) => (u.id === userId ? updatedUser : u))
          : [updatedUser, ...prev];
      });
      if (userId === currentUser?.id) {
        setCurrentUser(updatedUser);
      }
      addToast('تم حفظ التعديلات', 'تم تحديث التوثيق والأوسمة والصلاحيات بنجاح.', 'success');
      return updatedUser;
    } catch (err: unknown) {
      const { message } = getErrorInfo(err);
      addToast(
        'تعذر حفظ الصلاحيات والأوسمة',
        message || 'حدث خطأ أثناء تحديث بيانات التوثيق والأوسمة.',
        'error'
      );
      throw err;
    }
  };

  const deleteUserAccount = async (userId: string) => {
    if (!isAdmin) return;
    if (userId === currentUser?.id) {
      addToast('عملية غير مسموحة', 'لا يمكنك حذف حساب الأدمن النشط حالياً.', 'warning');
      return;
    }
    try {
      await supabaseAuthService.deleteUser(userId);
      setUsers((prev) => prev.filter((u) => u.id !== userId));
      setCards((prev) => prev.filter((c) => c.ownerId !== userId));
      void refreshIndividualTestingState();
      addToast('تم حذف الحساب', 'تم حذف الحساب وكافة تطبيقاته وبياناته بنجاح.', 'success');
    } catch (err: unknown) {
      console.error('Delete user error:', err);
      const { message } = getErrorInfo(err);
      addToast('فشل حذف الحساب', message || 'حدث خطأ أثناء حذف الحساب.', 'error');
    }
  };

  const getUserTrustProfile = (userId: string): UserTrustProfile => {
    const userReviews = reviews.filter((r) => r.targetUserId === userId);
    const totalReviews = userReviews.length;
    const positiveReviews = userReviews.filter((r) => r.type === 'positive').length;
    const negativeReviews = userReviews.filter((r) => r.type === 'negative').length;
    const positivePercentage =
      totalReviews > 0 ? Math.round((positiveReviews / totalReviews) * 100) : 100;
    const trustScore = positivePercentage;

    let tier: TrustTier = 'new';
    let tierLabel = 'مختبر جديد 🌱';

    if (totalReviews >= 15 && positivePercentage >= 90) {
      tier = 'expert';
      tierLabel = 'خبير اختبارات 🏆';
    } else if (totalReviews >= 5 && positivePercentage >= 80) {
      tier = 'trusted';
      tierLabel = 'مختبر موثوق ⭐';
    } else if (totalReviews >= 1) {
      tier = 'active';
      tierLabel = 'مختبر نشط ⚡';
    }

    return {
      userId,
      totalReviews,
      positiveReviews,
      negativeReviews,
      positivePercentage,
      trustScore,
      tier,
      tierLabel,
    };
  };

  const getReviewsForUser = (userId: string): UserReview[] => {
    return reviews.filter((r) => r.targetUserId === userId);
  };

  const markNotificationsRead = async () => {
    if (!currentUser) return;
    setNotifications((prev) =>
      prev.map((n) =>
        n.recipientId === currentUser.id && !n.isRead ? { ...n, isRead: true } : n
      )
    );
    try {
      await supabaseData.markNotificationsRead(currentUser.id);
    } catch (err) {
      console.warn('Mark notifications read warning:', err);
    }
  };

  const refreshData = () => {
    void refreshIndividualTestingState();
    void supabaseData
      .fetchAllCards({ preferAdminRpc: preferAdminCardsRpc })
      .then(setCards)
      .catch(() => {});
  };

  const myNotifications = useMemo(() => {
    if (!currentUser) return [];
    return notifications.filter((n) => n.recipientId === currentUser.id);
  }, [notifications, currentUser]);

  const unreadCount = useMemo(() => {
    return myNotifications.filter((n) => !n.isRead).length;
  }, [myNotifications]);

  const saveAnnouncementMarqueeSettings = async (
    settings: AnnouncementMarqueeSettings
  ): Promise<AnnouncementMarqueeSettings> => {
    if (!isAdmin && !hasStaffPermission('manage_ui')) {
      throw new Error('هذه الصلاحية غير متاحة لحسابك.');
    }
    try {
      const saved = await supabaseData.saveAnnouncementMarqueeSettings(settings);
      setAnnouncementMarqueeSettings(saved);
      addToast('تم حفظ الإعدادات', 'تم حفظ إعدادات شريط الإعلانات وتحديثها بنجاح.', 'success');
      return saved;
    } catch (err: unknown) {
      const message =
        err instanceof Error ? err.message : 'حدث خطأ أثناء حفظ إعدادات شريط الإعلانات.';
      addToast('تعذر حفظ إعدادات شريط الإعلانات', message, 'error');
      throw err;
    }
  };

  const resetAnnouncementMarqueeSettings = async (): Promise<AnnouncementMarqueeSettings> => {
    return saveAnnouncementMarqueeSettings(DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS);
  };


  return (
    <AppContext.Provider
      value={{
        currentUser,
        setCurrentUser,
        isAdmin,
        isStaffOrAdmin,
        hasStaffPermission,
        users,
        cards,
        notifications,
        myNotifications,
        localToasts,
        dismissLocalToast,
        unreadCount,
        reviews,

        soundEnabled,
        toggleSound,
        isAuthModalOpen,
        setIsAuthModalOpen,
        authStep,
        setAuthStep,
        pendingRegisterEmail,
        authFeedback,
        setAuthFeedback,

        isCreateTestModalOpen,
        setIsCreateTestModalOpen,
        openCreateTestModal,
        isNotificationsModalOpen,
        setIsNotificationsModalOpen,
        isAdminDashboardOpen,
        setIsAdminDashboardOpen,

        isWalletModalOpen,
        setIsWalletModalOpen,
        isTestingWorkspaceOpen,
        setIsTestingWorkspaceOpen,
        selectedTaskIdForWorkspace,
        setSelectedTaskIdForWorkspace,
        activeWorkspaceTab,
        setActiveWorkspaceTab,
        openTestingWorkspace,
        isViolationsModalOpen,
        setIsViolationsModalOpen,

        starSettings,
        wallet,
        myTasks,
        myProofs,
        incomingProofs,
        starTransactions,
        starTransfers,
        myViolations,
        serverUtcDate,
        isIndividualStateLoading,

        getUserTrustProfile,
        getReviewsForUser,

        refreshData,
        refreshIndividualTestingState,
        registerUserWithEmail,
        loginUserWithEmail,
        resendVerificationEmail,
        checkEmailConfirmed,
        sendPasswordReset,
        updatePassword,
        saveUserProfile,
        loginWithGoogle,
        logout,
        publishIndividualCard,
        startTestingApp,
        recordTaskStep,
        submitIndividualProof,
        reviewIndividualProof,

        adminUpdateStarSettings,
        adminGetStarDashboardState,
        adminUnfreezeUser,
        adminRestoreCard,
        adminAdjustUserStars,

        findCardByLocalLinkOrCode,
        toggleCardStatus,
        togglePinCard,
        toggleSuspendCard,
        setCardHidden,
        setCardFrame,
        updateUserAccountStatus,
        updateUserGovernance,
        deleteUserAccount,
        deleteTestCard,
        updateCardDetails,
        markNotificationsRead,
        addToast,

        announcementMarqueeSettings,
        saveAnnouncementMarqueeSettings,
        resetAnnouncementMarqueeSettings,
      }}
    >
      {children}
    </AppContext.Provider>
  );
};

export const useApp = () => {
  const context = useContext(AppContext);
  if (!context) {
    throw new Error('useApp must be used within an AppProvider');
  }
  return context;
};