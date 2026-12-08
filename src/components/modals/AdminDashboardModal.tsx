import React, { Suspense, lazy, memo, useCallback, useEffect, useMemo, useState } from 'react';
import { useApp } from '../../context/AppContext';
import {
  X,
  Shield,
  Pin,
  PinOff,
  EyeOff,
  Eye,
  Trash2,
  Ban,
  ShieldAlert,
  ShieldCheck,
  Search,
  Layers,
  Users,
  CheckCircle2,
  Save,
  Megaphone,
  Check,
  Loader2,
  Award,
  BadgeCheck,
  ChevronDown,
  ChevronUp,
  Star,
} from 'lucide-react';
import { AppImage } from '../common/AppImage';
import { UserBadgesInline } from '../common/UserBadgesInline';
import {
  STAFF_PERMISSION_LABELS,
  StaffPermissions,
  StaffRole,
  TestCard,
  USER_BADGE_DEFINITIONS,
  UserAccount,
} from '../../types';

const AdminStarsManagementTab = lazy(() => import('./admin/AdminStarsManagementTab'));
const AdminMarqueeSettingsTab = lazy(() => import('./admin/AdminMarqueeSettingsTab'));

interface AdminCardRowProps {
  card: TestCard;
  isBusy: boolean;
  isConfirmingDelete: boolean;
  onTogglePin: (cardId: string) => void;
  onToggleSuspend: (cardId: string) => void;
  onRequestDeleteConfirm: (cardId: string) => void;
  onCancelDeleteConfirm: () => void;
  onConfirmDelete: (cardId: string) => void;
}

const AdminCardRow: React.FC<AdminCardRowProps> = memo(
  ({
    card,
    isBusy,
    isConfirmingDelete,
    onTogglePin,
    onToggleSuspend,
    onRequestDeleteConfirm,
    onCancelDeleteConfirm,
    onConfirmDelete,
  }) => (
    <div
      className={`p-3.5 rounded-2xl border transition-all space-y-3 ${
        card.isSuspended
          ? 'bg-rose-950/20 border-rose-800/60'
          : card.isPinned
            ? 'bg-indigo-950/30 border-indigo-700/70'
            : 'bg-slate-800/60 border-slate-700/80'
      }`}
    >
      <div className="flex items-center justify-between gap-3">
        <div className="flex items-center gap-3 min-w-0">
          <AppImage
            src={card.appIcon}
            alt={card.appName}
            fallbackType="app"
            enableLightbox={false}
            thumbnailSize={44}
            containerClassName="rounded-xl shrink-0"
            className="w-11 h-11 rounded-xl object-cover border border-slate-700"
          />
          <div className="min-w-0">
            <div className="flex items-center gap-1.5 flex-wrap">
              <h4 className="text-xs font-black text-white truncate">{card.appName}</h4>
              {card.isPinned && (
                <span className="text-[10px] px-2 py-0.5 rounded-full bg-indigo-500/20 text-indigo-300 border border-indigo-500/30 font-bold">
                  مثبت في الأعلى
                </span>
              )}
              {card.isSuspended && (
                <span className="text-[10px] px-2 py-0.5 rounded-full bg-rose-500/20 text-rose-300 border border-rose-500/30 font-bold">
                  موقوف مؤقتاً
                </span>
              )}
              {card.status === 'insufficient_balance' && (
                <span className="text-[10px] px-2 py-0.5 rounded-full bg-amber-500/20 text-amber-300 border border-amber-500/30 font-bold">
                  رصيد غير كافٍ
                </span>
              )}
              {card.status === 'deleted_violations' && (
                <span className="text-[10px] px-2 py-0.5 rounded-full bg-rose-500/20 text-rose-300 border border-rose-500/30 font-bold">
                  محذوفة (انتهاء المهلة)
                </span>
              )}
              {card.status === 'completed' && (
                <span className="text-[10px] px-2 py-0.5 rounded-full bg-emerald-500/20 text-emerald-300 border border-emerald-500/30 font-bold">
                  مكتملة
                </span>
              )}
              <span className="text-[10px] px-2 py-0.5 rounded-full bg-amber-500/10 text-amber-300 border border-amber-500/25 font-bold tabular-nums">
                {card.rewardStarsSnapshot}⭐
              </span>
            </div>
            <p className="text-[11px] text-slate-400 truncate mt-0.5">
              المطور: {card.ownerName} • {card.joinedTestersCount} مختبر ({card.completedTestersCount} مكتمل)
            </p>
          </div>
        </div>
      </div>

      <div className="flex items-center gap-2 flex-wrap">
        <button
          type="button"
          disabled={isBusy}
          onClick={() => onTogglePin(card.id)}
          className={`px-3 py-1.5 rounded-xl text-[11px] font-bold flex items-center gap-1.5 transition-colors disabled:opacity-50 ${
            card.isPinned
              ? 'bg-indigo-600 text-white hover:bg-indigo-700'
              : 'bg-slate-800 text-indigo-300 border border-slate-700 hover:bg-slate-700'
          }`}
        >
          {card.isPinned ? <PinOff className="w-3.5 h-3.5" /> : <Pin className="w-3.5 h-3.5" />}
          <span>{card.isPinned ? 'إلغاء التثبيت' : 'تثبيت في الأعلى'}</span>
        </button>

        <button
          type="button"
          disabled={isBusy}
          onClick={() => onToggleSuspend(card.id)}
          className={`px-3 py-1.5 rounded-xl text-[11px] font-bold flex items-center gap-1.5 transition-colors disabled:opacity-50 ${
            card.isSuspended
              ? 'bg-emerald-600 text-white hover:bg-emerald-700'
              : 'bg-amber-600/20 text-amber-300 border border-amber-500/40 hover:bg-amber-600/30'
          }`}
        >
          {card.isSuspended ? <Eye className="w-3.5 h-3.5" /> : <EyeOff className="w-3.5 h-3.5" />}
          <span>{card.isSuspended ? 'إعادة إظهار التطبيق' : 'إيقاف الظهور مؤقتاً'}</span>
        </button>

        {isConfirmingDelete ? (
          <div className="flex items-center gap-1.5">
            <button
              type="button"
              disabled={isBusy}
              onClick={() => onConfirmDelete(card.id)}
              className="px-3 py-1.5 rounded-xl text-[11px] font-bold bg-rose-600 hover:bg-rose-700 text-white flex items-center gap-1 transition-colors disabled:opacity-50"
            >
              <Trash2 className="w-3.5 h-3.5" />
              <span>تأكيد الحذف النهائي</span>
            </button>
            <button
              type="button"
              disabled={isBusy}
              onClick={onCancelDeleteConfirm}
              className="px-2.5 py-1.5 rounded-xl text-[11px] font-bold bg-slate-700 hover:bg-slate-600 text-slate-200 transition-colors"
            >
              إلغاء
            </button>
          </div>
        ) : (
          <button
            type="button"
            disabled={isBusy}
            onClick={() => onRequestDeleteConfirm(card.id)}
            className="px-3 py-1.5 rounded-xl text-[11px] font-bold bg-rose-600/20 text-rose-300 border border-rose-500/40 hover:bg-rose-600 hover:text-white flex items-center gap-1.5 transition-colors disabled:opacity-50"
          >
            <Trash2 className="w-3.5 h-3.5" />
            <span>حذف نهائي</span>
          </button>
        )}
      </div>
    </div>
  )
);
AdminCardRow.displayName = 'AdminCardRow';

export const AdminDashboardModal: React.FC = () => {
  const {
    currentUser,
    isAdmin,
    hasStaffPermission,
    isAdminDashboardOpen,
    setIsAdminDashboardOpen,
    cards,
    users,
    togglePinCard,
    toggleSuspendCard,
    deleteTestCard,
    updateUserAccountStatus,
    updateUserGovernance,
    deleteUserAccount,
  } = useApp();

  const canManageCards = isAdmin || hasStaffPermission('manage_cards');
  const canModerateUsers = isAdmin || hasStaffPermission('moderate_users');
  const canGrantBadges = isAdmin || hasStaffPermission('grant_badges');
  const canViewUsersTab =
    isAdmin || hasStaffPermission('view_users') || canModerateUsers || canGrantBadges;
  const canManageUi = isAdmin || hasStaffPermission('manage_ui');
  const canAccessDashboard = isAdmin || canManageCards || canViewUsersTab || canManageUi;

  const [activeTab, setActiveTab] = useState<'cards' | 'users' | 'stars' | 'marquee'>('cards');
  const [searchQuery, setSearchQuery] = useState('');
  const [busyId, setBusyId] = useState<string | null>(null);
  const [confirmDeleteUserId, setConfirmDeleteUserId] = useState<string | null>(null);
  const [confirmDeleteCardId, setConfirmDeleteCardId] = useState<string | null>(null);
  const [confirmAdminToggleUserId, setConfirmAdminToggleUserId] = useState<string | null>(null);
  const [expandedGovUserId, setExpandedGovUserId] = useState<string | null>(null);
  const [govDraft, setGovDraft] = useState<{
    isVerifiedBadge: boolean;
    userBadges: string[];
    staffRole: StaffRole;
    staffPermissions: StaffPermissions;
  } | null>(null);
  const [savingGovUserId, setSavingGovUserId] = useState<string | null>(null);

  useEffect(() => {
    if (!isAdminDashboardOpen) {
      setExpandedGovUserId(null);
      setGovDraft(null);
      setConfirmDeleteUserId(null);
      setConfirmDeleteCardId(null);
      setConfirmAdminToggleUserId(null);
      return;
    }
    const allowedTabs: Array<'cards' | 'users' | 'stars' | 'marquee'> = [];
    if (canManageCards) allowedTabs.push('cards');
    if (canViewUsersTab) allowedTabs.push('users');
    if (isAdmin) allowedTabs.push('stars');
    if (canManageUi) allowedTabs.push('marquee');
    if (allowedTabs.length > 0 && !allowedTabs.includes(activeTab)) {
      setActiveTab(allowedTabs[0]);
    }
  }, [isAdminDashboardOpen, activeTab, isAdmin, canManageCards, canViewUsersTab, canManageUi]);

  const knownUsers = useMemo(() => {
    const map = new Map(users.map((u) => [u.id, u]));
    // Ensure any card owners not yet fetched from users table are still visible for moderation
    cards.forEach((c) => {
      if (!map.has(c.ownerId)) {
        map.set(c.ownerId, {
          id: c.ownerId,
          email: '',
          name: c.ownerName,
          avatarUrl: c.ownerAvatar,
          isEmailVerified: true,
          isAdmin: false,
          isBanned: false,
          isRestricted: false,
          createdAt: c.createdAt,
        });
      }
    });
    return Array.from(map.values());
  }, [users, cards]);

  const q = searchQuery.trim().toLowerCase();

  const filteredCards = useMemo(
    () =>
      [...cards]
        .sort((a, b) => (b.isPinned ? 1 : 0) - (a.isPinned ? 1 : 0))
        .filter((c) => {
          if (!q) return true;
          return (
            c.appName.toLowerCase().includes(q) ||
            c.ownerName.toLowerCase().includes(q) ||
            (c.localCode && c.localCode.toLowerCase().includes(q))
          );
        }),
    [cards, q]
  );

  const filteredUsers = useMemo(
    () =>
      knownUsers.filter((u) => {
        if (!q) return true;
        return (
          u.name.toLowerCase().includes(q) ||
          u.email.toLowerCase().includes(q) ||
          u.id.toLowerCase().includes(q)
        );
      }),
    [knownUsers, q]
  );

  const runAction = useCallback(async (id: string, fn: () => Promise<unknown>) => {
    setBusyId(id);
    try {
      await fn();
    } finally {
      setBusyId(null);
    }
  }, []);

  const handleTogglePinCard = useCallback(
    (cardId: string) => {
      void runAction(cardId, () => togglePinCard(cardId));
    },
    [runAction, togglePinCard]
  );

  const handleToggleSuspendCard = useCallback(
    (cardId: string) => {
      void runAction(cardId, () => toggleSuspendCard(cardId));
    },
    [runAction, toggleSuspendCard]
  );

  const handleDeleteCard = useCallback(
    (cardId: string) => {
      void runAction(cardId, async () => {
        await deleteTestCard(cardId);
        setConfirmDeleteCardId((prev) => (prev === cardId ? null : prev));
      });
    },
    [runAction, deleteTestCard]
  );

  const handleRequestDeleteCardConfirm = useCallback((cardId: string) => {
    setConfirmDeleteCardId(cardId);
  }, []);

  const handleCancelDeleteCardConfirm = useCallback(() => {
    setConfirmDeleteCardId(null);
  }, []);

  if (!isAdminDashboardOpen || !canAccessDashboard) return null;

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center p-3 sm:p-5 bg-slate-950/85 backdrop-blur-md overflow-y-auto"
      dir="rtl"
    >
      <div className="bg-slate-900 rounded-3xl max-w-2xl w-full p-5 sm:p-6 border border-slate-800 shadow-2xl relative my-6 max-h-[90vh] flex flex-col text-white">
        {/* Header */}
        <div className="flex items-center justify-between pb-4 border-b border-slate-800 shrink-0">
          <div className="flex items-center gap-3">
            <div className="w-11 h-11 rounded-2xl bg-indigo-500/15 text-indigo-400 border border-indigo-500/30 flex items-center justify-center">
              <Shield className="w-5 h-5" />
            </div>
            <div>
              <h3 className="text-base font-black text-white">
                {isAdmin ? 'لوحة تحكم الإدارة والرقابة' : 'لوحة تحكم الإشراف والرقابة'}
              </h3>
              <p className="text-[11px] text-slate-400 mt-0.5">
                {isAdmin
                  ? 'إدارة التطبيقات، التوثيق والأوسمة، الصلاحيات الإشرافية، وحظر أو تقييد الحسابات المخالفة'
                  : 'أدوات الرقابة والإدارة المفعّلة لك حسب صلاحياتك المخصصة'}
              </p>
            </div>
          </div>

          <div className="flex items-center gap-2">
            <button
              type="button"
              onClick={() => setIsAdminDashboardOpen(false)}
              className="p-2 rounded-xl text-slate-400 hover:text-white hover:bg-slate-800 transition-colors"
            >
              <X className="w-5 h-5" />
            </button>
          </div>
        </div>

        {/* Tabs & Search */}
        <div className="pt-4 space-y-3 shrink-0">
          <div className="grid grid-cols-2 sm:grid-cols-4 gap-2 p-1 rounded-2xl bg-slate-950 border border-slate-800">
            {canManageCards && (
              <button
                type="button"
                onClick={() => setActiveTab('cards')}
                className={`py-2 px-3 rounded-xl text-xs font-bold flex items-center justify-center gap-2 transition-colors ${
                  activeTab === 'cards'
                    ? 'bg-indigo-600 text-white shadow-xs'
                    : 'text-slate-400 hover:text-white'
                }`}
              >
                <Layers className="w-4 h-4" />
                <span>التطبيقات ({cards.length})</span>
              </button>
            )}
            {canViewUsersTab && (
              <button
                type="button"
                onClick={() => setActiveTab('users')}
                className={`py-2 px-3 rounded-xl text-xs font-bold flex items-center justify-center gap-2 transition-colors ${
                  activeTab === 'users'
                    ? 'bg-indigo-600 text-white shadow-xs'
                    : 'text-slate-400 hover:text-white'
                }`}
              >
                <Users className="w-4 h-4" />
                <span>الحسابات ({knownUsers.length})</span>
              </button>
            )}
            {isAdmin && (
              <button
                type="button"
                onClick={() => setActiveTab('stars')}
                className={`py-2 px-2.5 rounded-xl text-xs font-bold flex items-center justify-center gap-1.5 transition-colors ${
                  activeTab === 'stars'
                    ? 'bg-amber-500 text-slate-950 shadow-xs'
                    : 'text-slate-400 hover:text-white'
                }`}
              >
                <Star className="w-4 h-4" />
                <span>النجوم والاختبارات</span>
              </button>
            )}
            {canManageUi && (
              <button
                type="button"
                onClick={() => setActiveTab('marquee')}
                className={`py-2 px-2.5 rounded-xl text-xs font-bold flex items-center justify-center gap-1.5 transition-colors ${
                  activeTab === 'marquee'
                    ? 'bg-indigo-600 text-white shadow-xs'
                    : 'text-slate-400 hover:text-white'
                }`}
              >
                <Megaphone className="w-4 h-4 text-indigo-300" />
                <span>شريط الإعلانات</span>
              </button>
            )}
          </div>

          {activeTab !== 'stars' && activeTab !== 'marquee' && (
            <div className="relative">
              <Search className="w-4 h-4 text-slate-400 absolute right-3.5 top-1/2 -translate-y-1/2" />
              <input
                type="text"
                value={searchQuery}
                onChange={(e) => setSearchQuery(e.target.value)}
                placeholder={
                  activeTab === 'cards'
                    ? 'ابحث باسم التطبيق، المطور، أو الكود...'
                    : 'ابحث باسم المستخدم أو البريد الإلكتروني...'
                }
                className="w-full pr-10 pl-3 py-2.5 rounded-2xl bg-slate-800 border border-slate-700 text-xs text-white placeholder-slate-500 outline-none focus:ring-2 focus:ring-indigo-500/20"
              />
            </div>
          )}
        </div>

        {/* Scrollable Content */}
        <div className="overflow-y-auto flex-1 mt-4 space-y-2.5 pr-1 pl-1">
          {activeTab === 'stars' ? (
            <Suspense
              fallback={
                <div className="py-12 flex items-center justify-center gap-2 text-xs text-slate-400">
                  <Loader2 className="w-4 h-4 animate-spin" />
                  <span>جارٍ تحميل لوحة إدارة النجوم والاختبارات...</span>
                </div>
              }
            >
              <AdminStarsManagementTab />
            </Suspense>
          ) : activeTab === 'marquee' ? (
            <Suspense
              fallback={
                <div className="py-12 flex items-center justify-center gap-2 text-xs text-slate-400">
                  <Loader2 className="w-4 h-4 animate-spin" />
                  <span>جارٍ تحميل إعدادات الشريط...</span>
                </div>
              }
            >
              <AdminMarqueeSettingsTab />
            </Suspense>
          ) : activeTab === 'cards' ? (
            filteredCards.length === 0 ? (
              <div className="py-12 text-center text-xs text-slate-400">
                لا توجد تطبيقات مطابقة للبحث.
              </div>
            ) : (
              filteredCards.map((card) => (
                <AdminCardRow
                  key={card.id}
                  card={card}
                  isBusy={busyId === card.id}
                  isConfirmingDelete={confirmDeleteCardId === card.id}
                  onTogglePin={handleTogglePinCard}
                  onToggleSuspend={handleToggleSuspendCard}
                  onRequestDeleteConfirm={handleRequestDeleteCardConfirm}
                  onCancelDeleteConfirm={handleCancelDeleteCardConfirm}
                  onConfirmDelete={handleDeleteCard}
                />
              ))
            )
          ) : filteredUsers.length === 0 ? (
            <div className="py-12 text-center text-xs text-slate-400">
              لا توجد حسابات مطابقة للبحث.
            </div>
          ) : (
            filteredUsers.map((u: UserAccount) => {
              const isSelf = u.id === currentUser?.id;
              const isBusy = busyId === u.id || savingGovUserId === u.id;
              const canShowGovernanceEditor = canGrantBadges || (isAdmin && !isSelf);
              const isGovExpanded = expandedGovUserId === u.id && govDraft !== null;

              const toggleGovEditor = () => {
                if (expandedGovUserId === u.id) {
                  setExpandedGovUserId(null);
                  setGovDraft(null);
                  return;
                }
                setExpandedGovUserId(u.id);
                setGovDraft({
                  isVerifiedBadge: Boolean(u.isVerifiedBadge),
                  userBadges: Array.isArray(u.userBadges) ? [...u.userBadges] : [],
                  staffRole: u.staffRole || 'user',
                  staffPermissions: { ...(u.staffPermissions || {}) },
                });
              };

              return (
                <div
                  key={u.id}
                  className={`p-3.5 rounded-2xl border space-y-3 ${
                    u.isBanned
                      ? 'bg-rose-950/25 border-rose-800/70'
                      : u.isRestricted
                        ? 'bg-amber-950/20 border-amber-700/60'
                        : 'bg-slate-800/60 border-slate-700/80'
                  }`}
                >
                  <div className="flex items-center justify-between gap-3">
                    <div className="flex items-center gap-3 min-w-0">
                      <AppImage
                        src={u.avatarUrl}
                        alt={u.name}
                        fallbackType="avatar"
                        enableLightbox={false}
                        containerClassName="rounded-xl shrink-0"
                        className="w-10 h-10 rounded-xl object-cover border border-slate-700"
                      />
                      <div className="min-w-0">
                        <div className="flex items-center gap-1.5 flex-wrap">
                          <h4 className="text-xs font-black text-white truncate">{u.name}</h4>
                          <UserBadgesInline
                            isVerifiedBadge={u.isVerifiedBadge}
                            staffRole={u.staffRole}
                            userBadges={u.userBadges}
                            compact
                          />
                          {u.isAdmin && (
                            <span className="text-[10px] px-2 py-0.5 rounded-full bg-indigo-500/20 text-indigo-300 border border-indigo-500/30 font-bold">
                              أدمن
                            </span>
                          )}
                          {u.isBanned && (
                            <span className="text-[10px] px-2 py-0.5 rounded-full bg-rose-500/20 text-rose-300 border border-rose-500/30 font-bold">
                              محظور
                            </span>
                          )}
                          {u.isRestricted && !u.isBanned && (
                            <span className="text-[10px] px-2 py-0.5 rounded-full bg-amber-500/20 text-amber-300 border border-amber-500/30 font-bold">
                              مقيد
                            </span>
                          )}
                        </div>
                        <p className="text-[11px] text-slate-400 truncate mt-0.5" dir="ltr">
                          {u.email || u.id}
                        </p>
                      </div>
                    </div>
                  </div>

                  <div className="flex items-center gap-2 flex-wrap">
                    {canShowGovernanceEditor && (
                      <button
                        type="button"
                        disabled={isBusy}
                        onClick={toggleGovEditor}
                        className={`px-3 py-1.5 rounded-xl text-[11px] font-bold flex items-center gap-1.5 transition-colors disabled:opacity-50 ${
                          isGovExpanded
                            ? 'bg-sky-600 text-white'
                            : 'bg-sky-500/15 text-sky-300 border border-sky-500/35 hover:bg-sky-500/25'
                        }`}
                      >
                        <Award className="w-3.5 h-3.5" />
                        <span>{isAdmin && !isSelf ? 'التوثيق والأوسمة والصلاحيات' : 'التوثيق والأوسمة'}</span>
                        {isGovExpanded ? (
                          <ChevronUp className="w-3.5 h-3.5" />
                        ) : (
                          <ChevronDown className="w-3.5 h-3.5" />
                        )}
                      </button>
                    )}

                    {!isSelf && canModerateUsers && (!u.isAdmin || isAdmin) && (
                      <>
                        <button
                          type="button"
                          disabled={isBusy}
                          onClick={() =>
                            runAction(u.id, () =>
                              updateUserAccountStatus(u.id, { isBanned: !u.isBanned })
                            )
                          }
                          className={`px-3 py-1.5 rounded-xl text-[11px] font-bold flex items-center gap-1.5 transition-colors disabled:opacity-50 ${
                            u.isBanned
                              ? 'bg-emerald-600 text-white hover:bg-emerald-700'
                              : 'bg-rose-600/20 text-rose-300 border border-rose-500/40 hover:bg-rose-600 hover:text-white'
                          }`}
                        >
                          {u.isBanned ? (
                            <>
                              <CheckCircle2 className="w-3.5 h-3.5" />
                              <span>إلغاء الحظر</span>
                            </>
                          ) : (
                            <>
                              <Ban className="w-3.5 h-3.5" />
                              <span>حظر الحساب</span>
                            </>
                          )}
                        </button>

                        <button
                          type="button"
                          disabled={isBusy}
                          onClick={() =>
                            runAction(u.id, () =>
                              updateUserAccountStatus(u.id, { isRestricted: !u.isRestricted })
                            )
                          }
                          className={`px-3 py-1.5 rounded-xl text-[11px] font-bold flex items-center gap-1.5 transition-colors disabled:opacity-50 ${
                            u.isRestricted
                              ? 'bg-emerald-600/20 text-emerald-300 border border-emerald-500/40 hover:bg-emerald-600/30'
                              : 'bg-amber-600/20 text-amber-300 border border-amber-500/40 hover:bg-amber-600/30'
                          }`}
                        >
                          <ShieldAlert className="w-3.5 h-3.5" />
                          <span>{u.isRestricted ? 'إلغاء التقييد' : 'تقييد الحساب'}</span>
                        </button>
                      </>
                    )}

                    {!isSelf && isAdmin && (
                      <>
                        {confirmAdminToggleUserId === u.id ? (
                          <div className="flex items-center gap-1.5">
                            <button
                              type="button"
                              disabled={isBusy}
                              onClick={() =>
                                runAction(u.id, async () => {
                                  await updateUserAccountStatus(u.id, { isAdmin: !u.isAdmin });
                                  setConfirmAdminToggleUserId(null);
                                })
                              }
                              className={`px-3 py-1.5 rounded-xl text-[11px] font-bold text-white flex items-center gap-1 transition-colors disabled:opacity-50 ${
                                u.isAdmin
                                  ? 'bg-amber-600 hover:bg-amber-700'
                                  : 'bg-indigo-600 hover:bg-indigo-700'
                              }`}
                            >
                              <ShieldCheck className="w-3.5 h-3.5" />
                              <span>
                                {u.isAdmin ? 'تأكيد إزالة الأدمن' : 'تأكيد الترقية لأدمن'}
                              </span>
                            </button>
                            <button
                              type="button"
                              disabled={isBusy}
                              onClick={() => setConfirmAdminToggleUserId(null)}
                              className="px-2.5 py-1.5 rounded-xl text-[11px] font-bold bg-slate-700 hover:bg-slate-600 text-slate-200 transition-colors"
                            >
                              إلغاء
                            </button>
                          </div>
                        ) : (
                          <button
                            type="button"
                            disabled={isBusy}
                            onClick={() => setConfirmAdminToggleUserId(u.id)}
                            className={`px-3 py-1.5 rounded-xl text-[11px] font-bold flex items-center gap-1.5 transition-colors disabled:opacity-50 ${
                              u.isAdmin
                                ? 'bg-slate-700 text-slate-200 hover:bg-slate-600'
                                : 'bg-indigo-600/20 text-indigo-300 border border-indigo-500/40 hover:bg-indigo-600/30'
                            }`}
                          >
                            <ShieldCheck className="w-3.5 h-3.5" />
                            <span>{u.isAdmin ? 'إزالة صلاحية الأدمن' : 'ترقية لأدمن'}</span>
                          </button>
                        )}

                        {confirmDeleteUserId === u.id ? (
                          <div className="flex items-center gap-1.5">
                            <button
                              type="button"
                              disabled={isBusy}
                              onClick={() =>
                                runAction(u.id, async () => {
                                  await deleteUserAccount(u.id);
                                  setConfirmDeleteUserId(null);
                                })
                              }
                              className="px-3 py-1.5 rounded-xl text-[11px] font-bold bg-rose-600 hover:bg-rose-700 text-white flex items-center gap-1 transition-colors disabled:opacity-50"
                            >
                              <Trash2 className="w-3.5 h-3.5" />
                              <span>تأكيد الحذف</span>
                            </button>
                            <button
                              type="button"
                              disabled={isBusy}
                              onClick={() => setConfirmDeleteUserId(null)}
                              className="px-2.5 py-1.5 rounded-xl text-[11px] font-bold bg-slate-700 hover:bg-slate-600 text-slate-200 transition-colors"
                            >
                              إلغاء
                            </button>
                          </div>
                        ) : (
                          <button
                            type="button"
                            disabled={isBusy}
                            onClick={() => setConfirmDeleteUserId(u.id)}
                            className="px-3 py-1.5 rounded-xl text-[11px] font-bold bg-rose-600/20 text-rose-300 border border-rose-500/40 hover:bg-rose-600 hover:text-white flex items-center gap-1.5 transition-colors disabled:opacity-50"
                          >
                            <Trash2 className="w-3.5 h-3.5" />
                            <span>حذف الحساب</span>
                          </button>
                        )}
                      </>
                    )}
                  </div>

                  {/* Governance, Blue Verification & Staff Permissions Panel */}
                  {isGovExpanded && govDraft && (
                    <div className="rounded-2xl border border-slate-700/80 bg-slate-900/80 p-3.5 space-y-3.5">
                      {canGrantBadges && (
                        <>
                          {/* Blue Verification Checkmark */}
                          <div className="flex items-center justify-between gap-2 pb-2.5 border-b border-slate-800">
                            <div className="flex items-center gap-2">
                              <BadgeCheck className="w-4 h-4 text-sky-400 shrink-0" />
                              <div>
                                <p className="text-xs font-bold text-white">علامة التوثيق الزرقاء</p>
                                <p className="text-[10px] text-slate-400">
                                  تظهر بجانب اسم العضو في الواجهة والبطاقات
                                </p>
                              </div>
                            </div>
                            <button
                              type="button"
                              onClick={() =>
                                setGovDraft((prev) =>
                                  prev ? { ...prev, isVerifiedBadge: !prev.isVerifiedBadge } : prev
                                )
                              }
                              className={`px-3 py-1.5 rounded-xl text-[11px] font-black transition-colors ${
                                govDraft.isVerifiedBadge
                                  ? 'bg-sky-500 text-white'
                                  : 'bg-slate-800 text-slate-300 border border-slate-700 hover:bg-slate-700'
                              }`}
                            >
                              {govDraft.isVerifiedBadge ? 'موثّق ✓' : 'منح التوثيق'}
                            </button>
                          </div>

                          {/* Badges Multi-Select */}
                          <div className="space-y-2">
                            <p className="text-xs font-bold text-slate-200">أوسمة العضو</p>
                            <div className="flex flex-wrap gap-1.5">
                              {USER_BADGE_DEFINITIONS.map((def) => {
                                const selected = govDraft.userBadges.includes(def.key);
                                return (
                                  <button
                                    key={def.key}
                                    type="button"
                                    onClick={() =>
                                      setGovDraft((prev) => {
                                        if (!prev) return prev;
                                        const exists = prev.userBadges.includes(def.key);
                                        return {
                                          ...prev,
                                          userBadges: exists
                                            ? prev.userBadges.filter((b) => b !== def.key)
                                            : [...prev.userBadges, def.key],
                                        };
                                      })
                                    }
                                    className={`px-2.5 py-1 rounded-full text-[11px] font-bold border inline-flex items-center gap-1 transition-all ${
                                      selected
                                        ? `${def.colorClass} ring-1 ring-white/30`
                                        : 'bg-slate-800/70 text-slate-400 border-slate-700 hover:text-slate-200'
                                    }`}
                                  >
                                    {selected && <Check className="w-3 h-3" />}
                                    <span>{def.label}</span>
                                  </button>
                                );
                              })}
                            </div>
                          </div>
                        </>
                      )}

                      {isAdmin && !isSelf && (
                        <div className="space-y-3 pt-2.5 border-t border-slate-800">
                          <div className="space-y-2">
                            <p className="text-xs font-bold text-slate-200">الدور الإشرافي</p>
                            <div className="grid grid-cols-3 gap-2">
                              {(
                                [
                                  { value: 'user', label: 'مستخدم عادي' },
                                  { value: 'supervisor', label: 'مراقب' },
                                  { value: 'moderator', label: 'مشرف' },
                                ] as Array<{ value: StaffRole; label: string }>
                              ).map((roleOption) => {
                                const active = govDraft.staffRole === roleOption.value;
                                return (
                                  <button
                                    key={roleOption.value}
                                    type="button"
                                    onClick={() =>
                                      setGovDraft((prev) =>
                                        prev
                                          ? {
                                              ...prev,
                                              staffRole: roleOption.value,
                                              staffPermissions:
                                                roleOption.value === 'user'
                                                  ? {}
                                                  : prev.staffPermissions,
                                            }
                                          : prev
                                      )
                                    }
                                    className={`py-2 px-2 rounded-xl text-[11px] font-bold border transition-colors ${
                                      active
                                        ? 'bg-indigo-600 text-white border-indigo-400'
                                        : 'bg-slate-800/80 text-slate-300 border-slate-700 hover:bg-slate-700'
                                    }`}
                                  >
                                    {roleOption.label}
                                  </button>
                                );
                              })}
                            </div>
                          </div>

                          <div className="space-y-2">
                            <p className="text-xs font-bold text-slate-200">
                              الصلاحيات المخصصة {govDraft.staffRole === 'user' ? '(اختر مراقب أو مشرف أولاً)' : ''}
                            </p>
                            <div className="grid grid-cols-1 sm:grid-cols-2 gap-2">
                              {STAFF_PERMISSION_LABELS.map((perm) => {
                                const checked = Boolean(govDraft.staffPermissions[perm.key]);
                                const disabled = govDraft.staffRole === 'user';
                                return (
                                  <label
                                    key={perm.key}
                                    className={`flex items-center gap-2 rounded-xl border px-3 py-2 text-[11px] font-bold transition-colors ${
                                      disabled
                                        ? 'border-slate-800 bg-slate-900/40 text-slate-500 cursor-not-allowed'
                                        : checked
                                          ? 'border-indigo-500/50 bg-indigo-500/15 text-indigo-200 cursor-pointer'
                                          : 'border-slate-700/80 bg-slate-800/60 text-slate-300 cursor-pointer hover:border-slate-600'
                                    }`}
                                  >
                                    <input
                                      type="checkbox"
                                      disabled={disabled}
                                      checked={checked}
                                      onChange={(e) =>
                                        setGovDraft((prev) =>
                                          prev
                                            ? {
                                                ...prev,
                                                staffPermissions: {
                                                  ...prev.staffPermissions,
                                                  [perm.key]: e.target.checked,
                                                },
                                              }
                                            : prev
                                        )
                                      }
                                      className="rounded border-slate-600 bg-slate-900 text-indigo-500 focus:ring-indigo-500/30"
                                    />
                                    <span>{perm.label}</span>
                                  </label>
                                );
                              })}
                            </div>
                          </div>
                        </div>
                      )}

                      <div className="flex items-center justify-end gap-2 pt-2 border-t border-slate-800">
                        <button
                          type="button"
                          disabled={savingGovUserId === u.id}
                          onClick={() => {
                            setExpandedGovUserId(null);
                            setGovDraft(null);
                          }}
                          className="px-3 py-1.5 rounded-xl text-[11px] font-bold bg-slate-800 hover:bg-slate-700 text-slate-300 transition-colors"
                        >
                          إلغاء
                        </button>
                        <button
                          type="button"
                          disabled={savingGovUserId === u.id}
                          onClick={async () => {
                            if (!govDraft) return;
                            setSavingGovUserId(u.id);
                            try {
                              await updateUserGovernance(u.id, {
                                ...(canGrantBadges
                                  ? {
                                      isVerifiedBadge: govDraft.isVerifiedBadge,
                                      userBadges: govDraft.userBadges,
                                    }
                                  : {}),
                                ...(isAdmin && !isSelf
                                  ? {
                                      staffRole: govDraft.staffRole,
                                      staffPermissions:
                                        govDraft.staffRole === 'user' ? {} : govDraft.staffPermissions,
                                    }
                                  : {}),
                              });
                              setExpandedGovUserId(null);
                              setGovDraft(null);
                            } catch {
                              // Toast already surfaced by updateUserGovernance
                            } finally {
                              setSavingGovUserId(null);
                            }
                          }}
                          className="px-3.5 py-1.5 rounded-xl text-[11px] font-black bg-indigo-600 hover:bg-indigo-500 text-white inline-flex items-center gap-1.5 transition-colors disabled:opacity-50"
                        >
                          {savingGovUserId === u.id ? (
                            <Loader2 className="w-3.5 h-3.5 animate-spin" />
                          ) : (
                            <Save className="w-3.5 h-3.5" />
                          )}
                          <span>حفظ الصلاحيات والأوسمة</span>
                        </button>
                      </div>
                    </div>
                  )}
                </div>
              );
            })
          )}
        </div>
      </div>
    </div>
  );
};