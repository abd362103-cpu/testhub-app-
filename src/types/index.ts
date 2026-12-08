export type TrustTier = 'expert' | 'trusted' | 'active' | 'new';

export interface UserReview {
  id: string;
  targetUserId: string;
  targetCardId?: string;
  reviewerId: string;
  reviewerName: string;
  reviewerAvatar: string;
  type: 'positive' | 'negative';
  reason: string;
  comment?: string;
  createdAt: string;
}

export interface UserTrustProfile {
  userId: string;
  totalReviews: number;
  positiveReviews: number;
  negativeReviews: number;
  positivePercentage: number;
  trustScore: number;
  tier: TrustTier;
  tierLabel: string;
}

export type StaffRole = 'user' | 'supervisor' | 'moderator';

export type StaffPermissionKey =
  | 'view_users'
  | 'moderate_users'
  | 'manage_cards'
  | 'grant_badges'
  | 'manage_ui';

export type StaffPermissions = Partial<Record<StaffPermissionKey, boolean>>;

export type UserBadgeKey =
  | 'committed_tester'
  | 'trusted_tester'
  | 'testing_expert'
  | 'zero_violations'
  | 'pioneer'
  | 'top_tester'
  | 'helpful'
  | 'trusted_dev';

export interface UserBadgeDefinition {
  key: UserBadgeKey;
  label: string;
  colorClass: string;
  iconName: 'sparkles' | 'trophy' | 'heart' | 'shield' | 'crown';
}

export const USER_BADGE_DEFINITIONS: UserBadgeDefinition[] = [
  {
    key: 'committed_tester',
    label: 'مختبر ملتزم',
    colorClass: 'bg-emerald-500/15 text-emerald-300 border-emerald-500/35',
    iconName: 'sparkles',
  },
  {
    key: 'trusted_tester',
    label: 'مختبر موثوق',
    colorClass: 'bg-sky-500/15 text-sky-300 border-sky-500/35',
    iconName: 'shield',
  },
  {
    key: 'testing_expert',
    label: 'خبير اختبار',
    colorClass: 'bg-amber-500/15 text-amber-300 border-amber-500/35',
    iconName: 'crown',
  },
  {
    key: 'zero_violations',
    label: 'صاحب سجل خالٍ من المخالفات',
    colorClass: 'bg-teal-500/15 text-teal-300 border-teal-500/35',
    iconName: 'trophy',
  },
  {
    key: 'pioneer',
    label: 'رائد المنصة',
    colorClass: 'bg-amber-500/15 text-amber-300 border-amber-500/35',
    iconName: 'sparkles',
  },
  {
    key: 'top_tester',
    label: 'أفضل مختبر',
    colorClass: 'bg-emerald-500/15 text-emerald-300 border-emerald-500/35',
    iconName: 'trophy',
  },
  {
    key: 'helpful',
    label: 'متعاون',
    colorClass: 'bg-cyan-500/15 text-cyan-300 border-cyan-500/35',
    iconName: 'heart',
  },
  {
    key: 'trusted_dev',
    label: 'مطور موثوق',
    colorClass: 'bg-indigo-500/15 text-indigo-300 border-indigo-500/35',
    iconName: 'shield',
  },
];

export const STAFF_PERMISSION_LABELS: Array<{ key: StaffPermissionKey; label: string }> = [
  { key: 'view_users', label: 'عرض المستخدمين' },
  { key: 'moderate_users', label: 'حظر وتقييد المستخدمين' },
  { key: 'manage_cards', label: 'إدارة البطاقات' },
  { key: 'grant_badges', label: 'منح الأوسمة والتوثيق' },
  { key: 'manage_ui', label: 'تعديل مظهر الواجهة' },
];

export interface UserAccount {
  id: string;
  email: string;
  name: string;
  avatarUrl: string;
  isEmailVerified: boolean;
  isAdmin?: boolean;
  isBanned?: boolean;
  isRestricted?: boolean;
  isVerifiedBadge?: boolean;
  userBadges?: string[];
  staffRole?: StaffRole;
  staffPermissions?: StaffPermissions;
  negativeNotesCount?: number;
  trustScore?: number;
  trustTier?: TrustTier;
  trustTierLabel?: string;
  totalReviews?: number;
  createdAt: string;
}

export type CardStatus =
  | 'available'
  | 'testing'
  | 'completed'
  | 'insufficient_balance'
  | 'suspended'
  | 'deleted_violations';

export interface TestCard {
  id: string;
  localCode?: string;
  ownerId: string;
  ownerName: string;
  ownerAvatar: string;
  appIcon: string;
  appName: string;
  packageName?: string;
  status: CardStatus;
  rewardStarsSnapshot: number;
  downloadRewardSnapshot: number;
  dailyRewardSnapshot: number;
  requiredTestersCount?: number;
  joinedTestersCount: number;
  activeTestersCount: number;
  completedTestersCount: number;
  testingDaysCount: number;
  maxDailyDays: number;
  testingStartDate?: string;
  insufficientBalanceSince?: string | null;
  deletedReason?: string | null;
  deletedAt?: string | null;
  deletedBy?: string | null;
  groupUrl: string;
  webOptInUrl: string;
  downloadUrl: string;
  isPaused?: boolean;
  isPinned?: boolean;
  isSuspended?: boolean;
  createdAt: string;
}

export interface NotificationItem {
  id: string;
  recipientId: string;
  title: string;
  message: string;
  type: 'info' | 'success' | 'warning' | 'error' | 'uninstall_warning';
  isRead: boolean;
  createdAt: string;
  playSound?: boolean;
}

// ============================================================================
// Individual Star-Based App Testing Economy Types
// ============================================================================

export interface BadgeRulesConfig {
  committedTesterPoints: number;
  trustedTesterPoints: number;
  testingExpertPoints: number;
  zeroViolationRuns: number;
}

export interface StarSystemSettings {
  publishRewardStars: number;
  downloadProofRewardStars: number;
  dailyProofRewardStars: number;
  missedDayPenaltyStars: number;
  commitmentBonusStars: number;
  commitmentPointsPerCleanRun: number;
  graceDaysBeforeCardDelete: number;
  maxViolationsBeforeFreeze: number;
  testingDurationDays: number;
  badgeRules: BadgeRulesConfig;
  updatedAt?: string;
  updatedBy?: string | null;
}

export interface UserWallet {
  userId: string;
  availableStars: number;
  reservedStars: number;
  totalEarnedStars: number;
  totalSpentStars: number;
  totalPenaltiesPaid: number;
  totalPenaltiesReceived: number;
  violationsCount: number;
  commitmentPoints: number;
  negativeNotesCount: number;
  isFrozen: boolean;
  freezeReason?: string | null;
  frozenAt?: string | null;
  frozenBy?: string | null;
  updatedAt: string;
  // Optional admin hydrated user profile fields
  userName?: string;
  userEmail?: string;
  userAvatar?: string;
  isVerifiedBadge?: boolean;
  userBadges?: string[];
  isBanned?: boolean;
  isRestricted?: boolean;
}

export type StarTransactionType =
  | 'publish_bonus'
  | 'escrow_reserve'
  | 'escrow_release'
  | 'download_reward'
  | 'daily_reward'
  | 'missed_day_penalty_out'
  | 'missed_day_penalty_in'
  | 'commitment_bonus'
  | 'admin_adjustment';

export interface StarTransaction {
  id: string;
  userId: string;
  counterpartyUserId?: string | null;
  cardId?: string | null;
  taskId?: string | null;
  proofId?: string | null;
  txType: StarTransactionType;
  starsDelta: number;
  reservedDelta: number;
  balanceAfter: number;
  reservedAfter: number;
  reason: string;
  createdAt: string;
  userName?: string;
  appName?: string;
}

export type StarTransferType =
  | 'download_reward'
  | 'daily_reward'
  | 'missed_day_penalty'
  | 'admin_transfer';

export interface StarTransfer {
  id: string;
  fromUserId: string;
  toUserId: string;
  cardId?: string | null;
  taskId?: string | null;
  proofId?: string | null;
  transferType: StarTransferType;
  starsAmount: number;
  reason: string;
  createdAt: string;
  fromUserName?: string;
  toUserName?: string;
  appName?: string;
}

export type IndividualTaskStatus =
  | 'pending_steps'
  | 'awaiting_download_proof'
  | 'active'
  | 'completed'
  | 'paused_insufficient_balance'
  | 'cancelled'
  | 'deleted_card';

export type ProofVerificationStatus = 'pending' | 'accepted' | 'rejected';

export interface IndividualTestTask {
  id: string;
  cardId: string;
  appOwnerId: string;
  testerId: string;
  status: IndividualTaskStatus;
  googleGroupJoined: boolean;
  webOptInCompleted: boolean;
  downloadLinkClicked: boolean;
  googleGroupJoinedAt?: string | null;
  webOptInCompletedAt?: string | null;
  downloadLinkClickedAt?: string | null;
  downloadProofStatus: 'not_submitted' | ProofVerificationStatus;
  downloadProofRewarded: boolean;
  downloadRewardStars: number;
  dailyRewardStars: number;
  reservedStarsTotal: number;
  reservedStarsRemaining: number;
  totalRewardPaid: number;
  daysCompleted: number;
  targetDays: number;
  violationsCount: number;
  testingStartedAt?: string | null;
  testingEndsAt?: string | null;
  lastSettledUtcDate?: string | null;
  commitmentRewarded: boolean;
  createdAt: string;
  updatedAt: string;
  // Hydrated card/user metadata
  appName?: string;
  appIconUrl?: string;
  groupUrl?: string;
  webOptInUrl?: string;
  downloadUrl?: string;
  packageName?: string;
  ownerName?: string;
  ownerAvatar?: string;
  testerName?: string;
  cardStatus?: CardStatus;
}

export interface IndividualProofAttempt {
  id: string;
  proofId: string;
  taskId: string;
  attemptNumber: number;
  proofKind: 'download' | 'daily';
  storagePath: string;
  fileHash: string;
  testerNote?: string | null;
  status: ProofVerificationStatus;
  rejectionReason?: string | null;
  submittedAt: string;
  reviewedAt?: string | null;
  reviewedBy?: string | null;
}

export interface IndividualProof {
  id: string;
  taskId: string;
  cardId: string;
  appOwnerId: string;
  testerId: string;
  proofKind: 'download' | 'daily';
  proofUtcDate: string;
  dayNumber?: number | null;
  storagePath: string;
  fileHash: string;
  testerNote?: string | null;
  status: ProofVerificationStatus;
  attemptNumber: number;
  rejectionReason?: string | null;
  rewardStarsPaid: number;
  submittedAt: string;
  reviewedAt?: string | null;
  reviewedBy?: string | null;
  attempts: IndividualProofAttempt[];
  appName?: string;
  appIconUrl?: string;
  testerName?: string;
  testerAvatar?: string;
  ownerName?: string;
}

export interface UserViolation {
  id: string;
  userId: string;
  beneficiaryOwnerId?: string | null;
  cardId?: string | null;
  taskId?: string | null;
  violationDate: string;
  violationType: 'missed_daily_proof' | 'insufficient_balance_grace_expired';
  penaltyStarsDeducted: number;
  penaltyStarsTransferred: number;
  reason: string;
  createdAt: string;
  appName?: string;
  beneficiaryOwnerName?: string;
  userName?: string;
}

export interface AdminAuditLog {
  id: string;
  actorId: string;
  actorName?: string;
  actionType: string;
  targetUserId?: string | null;
  targetCardId?: string | null;
  details: Record<string, unknown>;
  createdAt: string;
}

export interface PublishIndividualCardResult {
  card: TestCard;
  wallet: UserWallet;
  bonusAwarded: number;
}

export interface StartIndividualTestResult {
  started: boolean;
  alreadyExists?: boolean;
  insufficientBalance?: boolean;
  requiredStars?: number;
  availableStars?: number;
  message?: string;
  task?: IndividualTestTask;
}

export interface MyIndividualTestingState {
  authenticated: boolean;
  serverNow: string;
  serverUtcDate: string;
  settings: StarSystemSettings;
  wallet: UserWallet;
  tasks: IndividualTestTask[];
  myProofs: IndividualProof[];
  incomingProofs: IndividualProof[];
  transactions: StarTransaction[];
  transfers: StarTransfer[];
  violations: UserViolation[];
}

export interface AdminStarDashboardState {
  settings: StarSystemSettings;
  wallets: UserWallet[];
  pendingProofs: IndividualProof[];
  activeTasks: IndividualTestTask[];
  transactions: StarTransaction[];
  transfers: StarTransfer[];
  violations: UserViolation[];
  deletedCards: TestCard[];
  auditLogs: AdminAuditLog[];
}

export type CreateCardStage =
  | 'validation'
  | 'image_processing'
  | 'image_upload'
  | 'card_publish'
  | 'wallet_bonus'
  | 'completed';

export type CreateCardErrorCategory =
  | 'missing_rpc'
  | 'rpc_signature_mismatch'
  | 'schema_cache_stale'
  | 'firebase_auth_required'
  | 'jwt_invalid'
  | 'supabase_third_party_auth_error'
  | 'auth_expired'
  | 'rls_denied'
  | 'storage_bucket_missing'
  | 'storage_permission_denied'
  | 'invalid_image_size'
  | 'invalid_image_type'
  | 'network_timeout'
  | 'image_processing_failed'
  | 'image_upload_failed'
  | 'card_creation_failed'
  | 'account_frozen'
  | 'identity_conflict'
  | 'saved_response_lost';

export interface CreateCardDiagnosticError {
  category: CreateCardErrorCategory;
  stage: CreateCardStage;
  stageLabel: string;
  userMessage: string;
  technicalReason: string;
  recommendedAction: string;
  errorCode?: string;
  timestamp: string;
  durationMs?: number;
}

export type AppImagePathType =
  | 'empty'
  | 'full_https_url'
  | 'full_http_url'
  | 'storage_public_url'
  | 'storage_signed_url'
  | 'storage_relative_path'
  | 'data_url'
  | 'blob_url'
  | 'malformed';

export type AppImageLoadStatus =
  | 'idle'
  | 'loading'
  | 'loaded'
  | 'recovered_signed'
  | 'recovered_fallback_url'
  | 'fallback_icon'
  | 'invalid_url';

export interface AppImageDiagnosticInfo {
  appId?: string;
  imageSource?: string;
  pathType: AppImagePathType;
  loadStatus: AppImageLoadStatus;
  failureReason?: string;
}

export interface AnnouncementMarqueeSettings {
  isEnabled: boolean;
  text: string;
  textColor: string;
  backgroundColor: string;
  borderColor: string;
  borderWidth: number;
  durationSeconds: number;
}

export interface IdentityAuditSummary {
  audited_at?: string;
  duplicate_emails: Array<{
    normalized_email: string;
    count: number;
    user_ids: string[];
  }>;
  admin_accounts: Array<{
    id: string;
    email: string;
    is_email_verified: boolean;
    is_banned: boolean;
    created_at: string;
  }>;
  identity_mappings_count: number;
  recovery_keys_summary: {
    total: number;
    active_unconsumed: number;
    consumed: number;
    expired_unconsumed: number;
  };
  orphan_records: {
    cards_without_owner: number;
    wallets_without_user: number;
    tasks_without_card_or_users: number;
    proofs_without_task: number;
    notifications_without_user: number;
  };
  storage_buckets: Array<{
    id: string;
    name: string;
    public: boolean;
    file_size_limit?: number | null;
    allowed_mime_types?: string[] | null;
  }>;
  storage_objects_summary: Array<{
    bucket_id: string;
    object_count: number;
    total_bytes: number;
  }>;
  unreferenced_storage_summary: Array<{
    bucket_id: string;
    unreferenced_count: number;
  }>;
}

export interface IdentityConflictInspection {
  total_users: number;
  admin_users: number;
  empty_email_users: number;
  duplicate_email_groups: Array<{
    normalized_email: string;
    rows_count: number;
    user_ids: string[];
  }>;
  orphan_cards: number;
  orphan_wallets: number;
  has_idx_users_email_unique: boolean;
  backup_schema_ready: boolean;
  backed_up_tables: string[];
  missing_public_tables_in_backup: string[];
}