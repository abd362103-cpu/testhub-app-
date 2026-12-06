import React, { useState, useEffect, useRef } from 'react';
import { useApp } from '../../context/AppContext';
import {
  UserCheck,
  LogOut,
  Bell,
  Shield,
  Star,
  ClipboardCheck,
  AlertTriangle,
  Award,
} from 'lucide-react';
import { AppImage } from '../common/AppImage';
import { AnnouncementMarquee } from './AnnouncementMarquee';
import { UserBadgesInline } from '../common/UserBadgesInline';

export const Header: React.FC = () => {
  const {
    currentUser,
    isAdmin,
    isStaffOrAdmin,
    hasStaffPermission,
    setIsAuthModalOpen,
    setAuthStep,
    logout,
    unreadCount,
    setIsNotificationsModalOpen,
    setIsAdminDashboardOpen,
    getUserTrustProfile,
    wallet,
    myTasks,
    incomingProofs,
    setIsWalletModalOpen,
    openTestingWorkspace,
    setIsViolationsModalOpen,
    announcementMarqueeSettings,
  } = useApp();

  const canAccessDashboard =
    isAdmin ||
    (isStaffOrAdmin &&
      (['view_users', 'moderate_users', 'manage_cards', 'grant_badges', 'manage_ui'] as const).some(
        (p) => hasStaffPermission(p)
      ));

  const [isProfileMenuOpen, setIsProfileMenuOpen] = useState(false);
  const [isLoggingOut, setIsLoggingOut] = useState(false);
  const menuContainerRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    if (!isProfileMenuOpen) return;
    const handlePointerDown = (e: MouseEvent | TouchEvent) => {
      if (menuContainerRef.current && !menuContainerRef.current.contains(e.target as Node)) {
        setIsProfileMenuOpen(false);
      }
    };
    const handleKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        setIsProfileMenuOpen(false);
      }
    };
    document.addEventListener('mousedown', handlePointerDown);
    document.addEventListener('touchstart', handlePointerDown);
    document.addEventListener('keydown', handleKeyDown);
    return () => {
      document.removeEventListener('mousedown', handlePointerDown);
      document.removeEventListener('touchstart', handlePointerDown);
      document.removeEventListener('keydown', handleKeyDown);
    };
  }, [isProfileMenuOpen]);

  const handleAuthClick = () => {
    if (currentUser) {
      setIsProfileMenuOpen((prev) => !prev);
    } else {
      setAuthStep('login');
      setIsAuthModalOpen(true);
    }
  };

  const pendingIncomingCount = incomingProofs.filter((p) => p.status === 'pending').length;
  const activeTesterTasksCount = myTasks.filter(
    (t) =>
      t.status === 'pending_steps' ||
      t.status === 'awaiting_download_proof' ||
      t.status === 'active'
  ).length;
  const availableStars = wallet?.availableStars ?? 0;
  const reservedStars = wallet?.reservedStars ?? 0;
  const violationsCount = wallet?.violationsCount ?? 0;
  const isFrozen = Boolean(wallet?.isFrozen);

  return (
    <header
      className="bg-slate-900/95 backdrop-blur-md border-b border-slate-800 sticky top-0 z-40 shadow-md py-3.5 px-4"
      dir="rtl"
    >
      <div className="max-w-7xl mx-auto space-y-3">
        {/* Line 1: App Title Alone in top row */}
        <div className="text-center sm:text-right">
          <h1 className="text-lg sm:text-xl font-black text-white tracking-wide flex items-center justify-center sm:justify-start gap-2">
            <img
              src="/app-icon.png"
              alt="TestHub"
              width={28}
              height={28}
              decoding="async"
              className="w-7 h-7 rounded-xl object-cover shrink-0 ring-1 ring-purple-500/40 shadow-xs"
            />
            <span>TestHub – منصة الاختبارات الفردية بنظام النجوم</span>
          </h1>
        </div>

        {/* Line 2: Account Button & Star Economy / Workspace / Violations / Notifications */}
        <div className="flex flex-wrap items-center justify-between gap-2.5 pt-1.5 border-t border-slate-800/80">
          {/* Register / Account Profile Button */}
          <div className="relative" ref={menuContainerRef}>
            <button
              type="button"
              onClick={handleAuthClick}
              className="px-3.5 py-2 rounded-xl bg-slate-800 hover:bg-slate-700 transition-colors flex items-center gap-2 text-xs font-bold text-white border border-slate-700 shadow-2xs whitespace-nowrap shrink-0"
            >
              {currentUser ? (
                <>
                  <AppImage
                    src={currentUser.avatarUrl}
                    alt={currentUser.name}
                    fallbackType="avatar"
                    enableLightbox={false}
                    containerClassName="rounded-lg shrink-0"
                    className="w-6 h-6 rounded-lg object-cover ring-2 ring-purple-500/40"
                  />
                  <span className="max-w-[120px] truncate">{currentUser.name}</span>
                  <UserBadgesInline
                    isVerifiedBadge={currentUser.isVerifiedBadge}
                    staffRole={currentUser.staffRole}
                    userBadges={currentUser.userBadges}
                    compact
                    showBadges={false}
                  />
                </>
              ) : (
                <>
                  <UserCheck className="w-4 h-4 text-purple-400 shrink-0" />
                  <span>تسجيل / حسابي</span>
                </>
              )}
            </button>

            {/* Profile Dropdown Menu */}
            {currentUser && isProfileMenuOpen && (
              <div className="absolute right-0 mt-2 w-72 bg-slate-900 rounded-2xl border border-slate-800 shadow-2xl p-4 z-50 animate-in fade-in slide-in-from-top-2">
                <div className="flex items-center gap-3 pb-3 border-b border-slate-800">
                  <AppImage
                    src={currentUser.avatarUrl}
                    alt={currentUser.name}
                    fallbackType="avatar"
                    containerClassName="rounded-xl shrink-0"
                    className="w-12 h-12 rounded-xl object-cover ring-2 ring-indigo-500/30"
                  />
                  <div className="min-w-0 flex-1">
                    <div className="flex items-center gap-1.5 flex-wrap">
                      <h4 className="text-xs font-bold text-white truncate">
                        {currentUser.name}
                      </h4>
                      <UserBadgesInline
                        isVerifiedBadge={currentUser.isVerifiedBadge}
                        staffRole={currentUser.staffRole}
                        userBadges={currentUser.userBadges}
                        compact
                      />
                    </div>
                    <p className="text-[10px] text-slate-400 truncate mt-0.5">
                      {currentUser.email}
                    </p>
                    {(() => {
                      const myTrust = getUserTrustProfile(currentUser.id);
                      return (
                        <div className="mt-1.5 flex items-center gap-1.5 flex-wrap">
                          <span className="text-[9px] font-bold px-2 py-0.5 rounded-full bg-indigo-500/10 text-indigo-300 border border-indigo-500/20">
                            {myTrust.tierLabel}
                          </span>
                          <span className="text-[9px] font-bold text-amber-300 tabular-nums">
                            {availableStars} ⭐
                          </span>
                          {isFrozen && (
                            <span className="text-[9px] font-black px-1.5 py-0.5 rounded-full bg-rose-500/20 text-rose-300 border border-rose-500/40">
                              مجمد
                            </span>
                          )}
                        </div>
                      );
                    })()}
                  </div>
                </div>

                <div className="pt-3 space-y-1 text-xs font-bold">
                  <button
                    type="button"
                    onClick={() => {
                      setIsProfileMenuOpen(false);
                      setIsWalletModalOpen(true);
                    }}
                    className="w-full text-right px-3 py-2 rounded-xl text-amber-300 hover:bg-amber-950/30 transition-colors flex items-center justify-between"
                  >
                    <span>محفظة النجوم وسجل الحركات</span>
                    <Star className="w-4 h-4 text-amber-400" />
                  </button>

                  <button
                    type="button"
                    onClick={() => {
                      setIsProfileMenuOpen(false);
                      openTestingWorkspace({ tab: 'tester' });
                    }}
                    className="w-full text-right px-3 py-2 rounded-xl text-indigo-300 hover:bg-indigo-950/40 transition-colors flex items-center justify-between"
                  >
                    <span>مساحة اختباراتي ومراجعاتي</span>
                    <ClipboardCheck className="w-4 h-4 text-indigo-400" />
                  </button>

                  <button
                    type="button"
                    onClick={() => {
                      setIsProfileMenuOpen(false);
                      setIsViolationsModalOpen(true);
                    }}
                    className="w-full text-right px-3 py-2 rounded-xl text-slate-200 hover:bg-slate-800 transition-colors flex items-center justify-between"
                  >
                    <span>سجل المخالفات ونقاط الالتزام</span>
                    <Award className="w-4 h-4 text-emerald-400" />
                  </button>

                  <button
                    type="button"
                    onClick={() => {
                      setIsProfileMenuOpen(false);
                      setAuthStep('profile');
                      setIsAuthModalOpen(true);
                    }}
                    className="w-full text-right px-3 py-2 rounded-xl text-slate-200 hover:bg-slate-800 transition-colors flex items-center justify-between"
                  >
                    <span>تعديل الملف الشخصي والصورة</span>
                    <UserCheck className="w-4 h-4 text-indigo-400" />
                  </button>

                  {canAccessDashboard && (
                    <button
                      type="button"
                      onClick={() => {
                        setIsProfileMenuOpen(false);
                        setIsAdminDashboardOpen(true);
                      }}
                      className="w-full text-right px-3 py-2 rounded-xl text-indigo-300 hover:bg-indigo-950/50 transition-colors flex items-center justify-between"
                    >
                      <span>{isAdmin ? 'لوحة تحكم الإدارة' : 'لوحة تحكم الإشراف'}</span>
                      <Shield className="w-4 h-4 text-indigo-400" />
                    </button>
                  )}

                  <button
                    type="button"
                    disabled={isLoggingOut}
                    onClick={async () => {
                      if (isLoggingOut) return;
                      setIsLoggingOut(true);
                      setIsProfileMenuOpen(false);
                      try {
                        await logout();
                      } finally {
                        setIsLoggingOut(false);
                      }
                    }}
                    className="w-full text-right px-3 py-2 rounded-xl text-rose-400 hover:bg-rose-950/30 transition-colors flex items-center justify-between disabled:opacity-50"
                  >
                    <span>تسجيل الخروج</span>
                    <LogOut className="w-4 h-4 text-rose-500" />
                  </button>
                </div>
              </div>
            )}
          </div>

          {/* Action Buttons Strip */}
          <div className="flex items-center gap-2 flex-wrap">
            {canAccessDashboard && (
              <button
                type="button"
                onClick={() => setIsAdminDashboardOpen(true)}
                className="px-2.5 py-1.5 rounded-xl bg-indigo-950 text-indigo-300 border border-indigo-800 hover:bg-indigo-900 transition-colors flex items-center gap-1.5 text-xs font-bold whitespace-nowrap shrink-0"
                title={isAdmin ? 'لوحة تحكم الإدارة' : 'لوحة تحكم الإشراف'}
              >
                <Shield className="w-3.5 h-3.5 text-indigo-400 shrink-0" />
                <span className="hidden sm:inline">{isAdmin ? 'الإدارة' : 'الإشراف'}</span>
              </button>
            )}

            {currentUser && (
              <>
                {/* Wallet / Stars Pill */}
                <button
                  type="button"
                  onClick={() => setIsWalletModalOpen(true)}
                  className="px-2.5 py-1.5 rounded-xl bg-amber-500/15 hover:bg-amber-500/25 text-amber-200 border border-amber-500/40 transition-colors flex items-center gap-1.5 text-xs font-black whitespace-nowrap shrink-0"
                  title={`الرصيد المتاح: ${availableStars} نجمة • المحجوز مؤقتاً: ${reservedStars} نجمة`}
                >
                  <Star className="w-3.5 h-3.5 text-amber-400 fill-amber-400 shrink-0" />
                  <span className="tabular-nums">{availableStars}</span>
                  {reservedStars > 0 && (
                    <span className="hidden md:inline text-[10px] font-bold text-amber-300/80 tabular-nums">
                      (+{reservedStars} محجوز)
                    </span>
                  )}
                </button>

                {/* My Tests & Incoming Reviews Button */}
                <button
                  type="button"
                  onClick={() =>
                    openTestingWorkspace({
                      tab: pendingIncomingCount > 0 && activeTesterTasksCount === 0 ? 'incoming' : 'tester',
                    })
                  }
                  className="px-2.5 py-1.5 rounded-xl bg-indigo-950 text-indigo-200 border border-indigo-700/70 hover:bg-indigo-900 transition-colors flex items-center gap-1.5 text-xs font-bold relative whitespace-nowrap shrink-0"
                  title="إدارة مهام الاختبار الـ 14 يوماً ومراجعة إثباتات تطبيقاتك"
                >
                  <ClipboardCheck className="w-3.5 h-3.5 text-indigo-400 shrink-0" />
                  <span className="hidden sm:inline">اختباراتي ومراجعاتي</span>
                  {(activeTesterTasksCount > 0 || pendingIncomingCount > 0) && (
                    <span className="px-1.5 py-0.5 rounded-full text-[10px] font-black tabular-nums bg-indigo-600 text-white">
                      {activeTesterTasksCount + pendingIncomingCount}
                    </span>
                  )}
                  {pendingIncomingCount > 0 && (
                    <span
                      className="w-2 h-2 rounded-full bg-amber-400 shrink-0"
                      title={`${pendingIncomingCount} إثبات بانتظار مراجعتك`}
                    />
                  )}
                </button>

                {/* Violations & Commitment Button */}
                <button
                  type="button"
                  onClick={() => setIsViolationsModalOpen(true)}
                  className={`px-2.5 py-1.5 rounded-xl border transition-colors flex items-center gap-1.5 text-xs font-bold whitespace-nowrap shrink-0 ${
                    isFrozen
                      ? 'bg-rose-950/80 text-rose-200 border-rose-500/60 hover:bg-rose-900/80'
                      : violationsCount > 0
                        ? 'bg-amber-950/60 text-amber-200 border-amber-600/50 hover:bg-amber-900/60'
                        : 'bg-slate-800 text-slate-200 border-slate-700 hover:bg-slate-700'
                  }`}
                  title="سجل المخالفات ونقاط الالتزام والأوسمة"
                >
                  {isFrozen || violationsCount > 0 ? (
                    <AlertTriangle
                      className={`w-3.5 h-3.5 shrink-0 ${
                        isFrozen ? 'text-rose-400' : 'text-amber-400'
                      }`}
                    />
                  ) : (
                    <Award className="w-3.5 h-3.5 text-emerald-400 shrink-0" />
                  )}
                  <span className="hidden md:inline">
                    {isFrozen ? 'حساب مجمد' : 'الالتزام والمخالفات'}
                  </span>
                  {violationsCount > 0 && (
                    <span className="px-1.5 py-0.5 rounded-full text-[10px] font-black tabular-nums bg-rose-600 text-white">
                      {violationsCount}
                    </span>
                  )}
                </button>
              </>
            )}

            {/* Notification Bell */}
            <button
              type="button"
              onClick={() => setIsNotificationsModalOpen(true)}
              className="p-2 rounded-xl bg-slate-800 text-slate-200 hover:bg-slate-700 transition-colors relative shrink-0"
              title="الإشعارات البصرية والتنبيهات"
            >
              <Bell className="w-4 h-4" />
              {unreadCount > 0 && (
                <span className="absolute -top-1 -right-1 bg-rose-600 text-white font-black text-[10px] w-5 h-5 rounded-full flex items-center justify-center animate-bounce shadow-xs tabular-nums">
                  {unreadCount}
                </span>
              )}
            </button>
          </div>
        </div>

        {/* Line 3: Admin-configured Animated Announcement Marquee */}
        <AnnouncementMarquee settings={announcementMarqueeSettings} />
      </div>
    </header>
  );
};