import React, { useMemo, useState } from 'react';
import { useApp } from '../../context/AppContext';
import {
  Search,
  PlusCircle,
  Star,
  CheckCircle2,
  Clock3,
  Smartphone,
  ChevronDown,
  BookOpen,
  Lock,
  AlertTriangle,
  Pin,
  Users,
  Sparkles,
  Trash2,
  ClipboardCheck,
  Loader2,
  EyeOff,
  X,
} from 'lucide-react';
import { AppImage } from '../common/AppImage';
import { UserBadgesInline } from '../common/UserBadgesInline';
import { CardStatus, TestCard } from '../../types';

type CardFilterTab = 'all' | 'available' | 'mine' | 'my_tests' | 'unavailable';

function getStatusBadgeInfo(card: TestCard): {
  label: string;
  className: string;
} {
  switch (card.status) {
    case 'insufficient_balance':
      return {
        label: 'غير متاحة لنقص الرصيد',
        className: 'bg-amber-500/15 text-amber-300 border-amber-500/35',
      };
    case 'suspended':
      return {
        label: 'موقوفة إدارياً',
        className: 'bg-rose-500/15 text-rose-300 border-rose-500/35',
      };
    case 'deleted_violations':
      return {
        label: 'محذوفة للمخالفات',
        className: 'bg-rose-950/60 text-rose-300 border-rose-500/40',
      };
    case 'completed':
      return {
        label: 'مكتملة 14/14',
        className: 'bg-teal-500/15 text-teal-300 border-teal-500/35',
      };
    case 'testing':
      return {
        label: 'قيد الاختبار',
        className: 'bg-indigo-500/15 text-indigo-300 border-indigo-500/35',
      };
    case 'available':
    default:
      return {
        label: 'متاحة للاختبار',
        className: 'bg-emerald-500/15 text-emerald-300 border-emerald-500/35',
      };
  }
}

const CARD_FRAME_COLORS: Record<string, string> = {
  gold: '#fbbf24', royal: '#a78bfa', neon: '#67e8f9', emerald: '#34d399', ruby: '#fb7185', double: '#fbbf24',
};

function getCardFrameStyle(card: TestCard, target: 'compact' | 'details'): React.CSSProperties {
  const scope = card.frameScope || 'both';
  const applies = scope === 'both' || scope === target;
  const frame = card.frameStyle || 'none';
  if (!applies || frame === 'none') return {};
  const color = /^#[0-9a-fA-F]{6}$/.test(card.frameColor || '') ? card.frameColor! : (CARD_FRAME_COLORS[frame] || '#fbbf24');
  const thickness = Math.min(8, Math.max(1, Number(card.frameThickness || 2)));
  return { borderColor: color, borderWidth: `${thickness}px`, borderStyle: frame === 'double' ? 'double' : 'solid', boxShadow: `0 0 0 1px ${color}55, 0 0 16px ${color}44` };
}

export const TestCardGrid: React.FC = () => {
  const {
    currentUser,
    isAdmin,
    hasStaffPermission,
    users,
    cards,
    myTasks,
    wallet,
    starSettings,
    openCreateTestModal,
    startTestingApp,
    openTestingWorkspace,
    deleteTestCard,
    updateCardDetails,
    setCardHidden,
    setCardFrame,
    getUserTrustProfile,
    setIsViolationsModalOpen,
    addToast,
  } = useApp();

  const [search, setSearch] = useState('');
  const [filterTab, setFilterTab] = useState<CardFilterTab>('all');
  const [startingCardId, setStartingCardId] = useState<string | null>(null);
  const [confirmDeleteCardId, setConfirmDeleteCardId] = useState<string | null>(null);
  const [deletingCardId, setDeletingCardId] = useState<string | null>(null);
  const [selectedCardId, setSelectedCardId] = useState<string | null>(null);
  const [editingCardId, setEditingCardId] = useState<string | null>(null);
  const [editAppName, setEditAppName] = useState('');
  const [editAppIcon, setEditAppIcon] = useState('');
  const [editGroupUrl, setEditGroupUrl] = useState('');
  const [editOptInUrl, setEditOptInUrl] = useState('');
  const [editDownloadUrl, setEditDownloadUrl] = useState('');
  const [editPackageName, setEditPackageName] = useState('');

  const usersById = useMemo(() => new Map(users.map((u) => [u.id, u])), [users]);
  const myTaskByCardId = useMemo(
    () => new Map(myTasks.map((t) => [t.cardId, t])),
    [myTasks]
  );

  const visibleCards = useMemo(() => {
    const q = search.trim().toLowerCase();

    const filtered = cards.filter((card) => {
      const isMine = Boolean(currentUser && card.ownerId === currentUser.id);
      const hasMyTask = myTaskByCardId.has(card.id);
      const isDarkened =
        card.status === 'insufficient_balance' ||
        card.status === 'suspended' ||
        card.status === 'deleted_violations';

      // Hide deleted cards unless owner
      if (card.status === 'deleted_violations' && !isMine) {
        return false;
      }

      if (filterTab === 'available' && (isDarkened || card.status === 'completed')) {
        return false;
      }
      if (filterTab === 'mine' && !isMine) {
        return false;
      }
      if (filterTab === 'my_tests' && !hasMyTask) {
        return false;
      }
      if (filterTab === 'unavailable' && !isDarkened && card.status !== 'completed') {
        return false;
      }

      if (!q) return true;
      return (
        card.appName.toLowerCase().includes(q) ||
        card.ownerName.toLowerCase().includes(q) ||
        (card.packageName && card.packageName.toLowerCase().includes(q)) ||
        (card.localCode && card.localCode.toLowerCase().includes(q))
      );
    });

    const rankStatus = (s: CardStatus) => {
      if (s === 'available' || s === 'testing') return 0;
      if (s === 'completed') return 1;
      return 2;
    };

    return [...filtered].sort((a, b) => {
      if (Boolean(a.isPinned) !== Boolean(b.isPinned)) return a.isPinned ? -1 : 1;
      const rA = rankStatus(a.status);
      const rB = rankStatus(b.status);
      if (rA !== rB) return rA - rB;
      return new Date(b.createdAt).getTime() - new Date(a.createdAt).getTime();
    });
  }, [cards, search, filterTab, currentUser, myTaskByCardId]);

  const handleStartTesting = async (cardId: string) => {
    if (startingCardId) return;
    setStartingCardId(cardId);
    try {
      await startTestingApp(cardId);
    } catch (err: unknown) {
      const msg =
        err instanceof Error && err.message
          ? err.message
          : 'حدث خطأ غير متوقع أثناء محاولة بدء الاختبار.';
      addToast('تعذر بدء الاختبار', msg, 'error');
    } finally {
      setStartingCardId(null);
    }
  };

  const handleSaveCardEdits = async (cardId: string) => {
    try {
      await updateCardDetails(cardId, {
        appName: editAppName.trim(),
        appIcon: editAppIcon.trim(),
        groupUrl: editGroupUrl.trim(),
        webOptInUrl: editOptInUrl.trim(),
        downloadUrl: editDownloadUrl.trim(),
        packageName: editPackageName.trim(),
      });
      setEditingCardId(null);
    } catch (err) {
      addToast('تعذر حفظ التعديلات', err instanceof Error ? err.message : 'تحقق من البيانات وحاول مجدداً.', 'error');
    }
  };

  const handleDeleteOwnCard = async (cardId: string) => {
    setDeletingCardId(cardId);
    try {
      await deleteTestCard(cardId);
      setConfirmDeleteCardId(null);
    } finally {
      setDeletingCardId(null);
    }
  };

  return (
    <section className="space-y-6" dir="rtl">
      {/* Frozen / Restricted Warning Banner */}
      {wallet?.isFrozen && (
        <div className="rounded-3xl border border-rose-500/50 bg-rose-950/50 p-4 sm:p-5 flex flex-wrap items-center justify-between gap-3 shadow-lg">
          <div className="flex items-start gap-3">
            <AlertTriangle className="w-5 h-5 text-rose-400 shrink-0 mt-0.5" />
            <div className="space-y-1 text-xs">
              <p className="font-black text-rose-100 text-sm">
                حسابك مجمد مؤقتاً بسبب المخالفات ({wallet.violationsCount} /{' '}
                {starSettings.maxViolationsBeforeFreeze})
              </p>
              <p className="text-rose-200/90 leading-relaxed">
                {wallet.freezeReason ||
                  'تم تعليق نشر التطبيقات وبدء اختبارات جديدة حتى تتم مراجعة حسابك من الإدارة.'}
              </p>
            </div>
          </div>
          <button
            type="button"
            onClick={() => setIsViolationsModalOpen(true)}
            className="px-4 py-2 rounded-xl bg-rose-600 hover:bg-rose-500 text-white text-xs font-black whitespace-nowrap shrink-0"
          >
            عرض تفاصيل المخالفات
          </button>
        </div>
      )}

      {/* Top Hero Banner: Individual Star Economy Overview + Publish CTA */}
      <div className="rounded-3xl border border-slate-800/90 bg-gradient-to-br from-slate-900 via-slate-900 to-purple-950/45 p-5 sm:p-6 shadow-xl space-y-4">
        <div className="flex flex-col lg:flex-row lg:items-center lg:justify-between gap-4">
          <div className="space-y-1.5 min-w-0">
            <h2 className="text-xl sm:text-2xl font-black text-white flex items-center gap-2">
              <Sparkles className="w-5 h-5 text-amber-400 shrink-0" />
              <span>بطاقات الاختبار الفردي بنظام النجوم</span>
            </h2>
            <p className="text-xs sm:text-sm text-slate-300 leading-relaxed max-w-3xl">
              اختبر أي تطبيق بشكل مستقل لمدة{' '}
              <span className="font-black text-white tabular-nums">
                {starSettings.testingDurationDays} يوماً
              </span>{' '}
              واكسب النجوم مع كل خطوة موثقة. تُحجز نجوم مكافأتك مؤقتاً من رصيد صاحب التطبيق لحماية
              جهدك.
            </p>
          </div>

          <button
            type="button"
            onClick={openCreateTestModal}
            className="px-5 py-3 rounded-2xl bg-purple-600 hover:bg-purple-500 text-white text-xs sm:text-sm font-black shadow-lg shadow-purple-600/25 ring-1 ring-purple-400/30 inline-flex items-center justify-center gap-2 transition-colors whitespace-nowrap shrink-0"
          >
            <PlusCircle className="w-4 h-4 shrink-0" />
            <span>نشر تطبيق جديد (+{starSettings.publishRewardStars} ⭐)</span>
          </button>
        </div>

        {/* Economy Quick Summary Row */}
        <div className="grid grid-cols-2 sm:grid-cols-4 gap-2.5 pt-2 border-t border-slate-800/80 text-xs">
          <div className="rounded-2xl bg-slate-950/75 border border-slate-800 p-3">
            <span className="text-[10px] text-slate-400 block">مكافأة نشر تطبيق</span>
            <span className="font-black text-amber-300 tabular-nums">
              +{starSettings.publishRewardStars} ⭐ فورية
            </span>
          </div>
          <div className="rounded-2xl bg-slate-950/75 border border-slate-800 p-3">
            <span className="text-[10px] text-slate-400 block">إثبات التنزيل الأول</span>
            <span className="font-black text-emerald-300 tabular-nums">
              +{starSettings.downloadProofRewardStars} ⭐
            </span>
          </div>
          <div className="rounded-2xl bg-slate-950/75 border border-slate-800 p-3">
            <span className="text-[10px] text-slate-400 block">الإثبات اليومي × {starSettings.testingDurationDays}</span>
            <span className="font-black text-purple-300 tabular-nums">
              +{starSettings.dailyProofRewardStars} ⭐ / يوم
            </span>
          </div>
          <div className="rounded-2xl bg-slate-950/75 border border-slate-800 p-3">
            <span className="text-[10px] text-slate-400 block">مكافأة إتمام بلا مخالفات</span>
            <span className="font-black text-teal-300 tabular-nums">
              +{starSettings.commitmentBonusStars} ⭐ + وسام
            </span>
          </div>
        </div>
      </div>

      {/* Search & Filter Tabs */}
      <div className="space-y-3">
        <div className="relative">
          <Search className="absolute right-4 top-1/2 h-4 w-4 -translate-y-1/2 text-slate-500" />
          <input
            value={search}
            onChange={(e) => setSearch(e.target.value)}
            placeholder="ابحث باسم التطبيق، اسم الحزمة (com.example.app)، أو اسم المطور..."
            className="w-full rounded-2xl border border-slate-800 bg-slate-900 py-3.5 pr-11 pl-4 text-sm text-white outline-none focus:border-purple-500 transition shadow-inner"
          />
        </div>

        <div className="flex flex-wrap items-center gap-2">
          {(
            [
              { id: 'all', label: `الكل (${cards.length})` },
              { id: 'available', label: 'متاحة للاختبار' },
              ...(currentUser
                ? [
                    { id: 'mine', label: 'تطبيقاتي' },
                    { id: 'my_tests', label: `اختباراتي الجارية (${myTasks.length})` },
                  ]
                : []),
              { id: 'unavailable', label: 'غير متاحة / مكتملة' },
            ] as Array<{ id: CardFilterTab; label: string }>
          ).map((tab) => (
            <button
              key={tab.id}
              type="button"
              onClick={() => setFilterTab(tab.id)}
              className={`px-3.5 py-2 rounded-xl text-xs font-bold border transition-colors whitespace-nowrap shrink-0 ${
                filterTab === tab.id
                  ? 'bg-purple-600 text-white border-purple-500 shadow-sm shadow-purple-600/20'
                  : 'bg-slate-900 text-slate-300 border-slate-800 hover:bg-slate-800'
              }`}
            >
              {tab.label}
            </button>
          ))}
        </div>
      </div>

      {/* App Cards Grid */}
      {visibleCards.length === 0 ? (
        <div className="rounded-3xl border border-dashed border-slate-700 bg-slate-900/60 px-5 py-16 text-center space-y-2">
          <Smartphone className="mx-auto h-10 w-10 text-slate-600" />
          <p className="font-bold text-slate-200">لا توجد تطبيقات مطابقة للعرض حالياً</p>
          <p className="text-xs text-slate-500">
            يمكنك نشر تطبيقك الآن للحصول على +{starSettings.publishRewardStars} ⭐ مكافأة ترحيبية.
          </p>
        </div>
      ) : (
        <div className="grid grid-cols-3 sm:grid-cols-4 md:grid-cols-5 lg:grid-cols-6 xl:grid-cols-7 gap-2.5 sm:gap-3">
          {visibleCards.map((card) => {
            const isMine = Boolean(currentUser && card.ownerId === currentUser.id);
            const myTask = myTaskByCardId.get(card.id);
            const ownerProfile = usersById.get(card.ownerId);
            const trust = getUserTrustProfile(card.ownerId);
            const statusInfo = getStatusBadgeInfo(card);
            const isInsufficient = card.status === 'insufficient_balance';
            const isSuspended = card.status === 'suspended';
            const isDeletedViolations = card.status === 'deleted_violations';
            const isDarkened = isInsufficient || isSuspended || isDeletedViolations;
            const isStarting = startingCardId === card.id;

            return (
              <React.Fragment key={card.id}>
                <button
                  type="button"
                  onClick={() => setSelectedCardId(card.id)}
                  aria-label={`عرض تفاصيل تطبيق ${card.appName}`}
                  style={getCardFrameStyle(card, 'compact')}
                  className={`group relative min-w-0 rounded-2xl border p-2.5 flex flex-col items-center gap-2 text-center transition-all duration-200 hover:-translate-y-0.5 hover:border-purple-400/70 hover:bg-slate-800/90 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-purple-400 ${
                    isDarkened
                      ? 'opacity-65 grayscale-[35%] border-amber-500/40 bg-slate-900/60'
                      : card.isPinned
                        ? 'border-indigo-500/60 bg-gradient-to-b from-slate-900 to-indigo-950/40 shadow-lg'
                        : 'border-slate-800 bg-slate-900 shadow-md'
                  }`}
                >
                  {card.isPinned && (
                    <span className="absolute top-1.5 left-1.5 text-indigo-300" title="بطاقة مثبتة">
                      <Pin className="w-3 h-3" />
                    </span>
                  )}
                  {isMine && (
                    <span className="absolute top-1.5 right-1.5 rounded-full bg-emerald-500/15 px-1.5 py-0.5 text-[8px] font-black text-emerald-300">
                      تطبيقي
                    </span>
                  )}
                  <AppImage
                    src={card.appIcon}
                    alt={card.appName}
                    appId={card.id}
                    imageSource="card_grid"
                    fallbackType="app"
                    enableLightbox={false}
                    containerClassName="w-14 h-14 rounded-2xl shrink-0 bg-slate-950 border border-slate-700 p-1 mt-1"
                    className="w-full h-full object-contain rounded-xl"
                  />
                  <span className="w-full truncate text-[11px] font-black text-white">
                    {card.appName}
                  </span>
                  <span className={`max-w-full truncate rounded-full border px-2 py-0.5 text-[9px] font-bold ${statusInfo.className}`}>
                    {statusInfo.label}
                  </span>
                  <span className="text-[9px] text-slate-500 group-hover:text-purple-300">
                    اضغط للتفاصيل
                  </span>
                </button>

                {selectedCardId === card.id && (
                  <div
                    className="fixed inset-0 z-[100] flex items-end sm:items-center justify-center bg-black/80 p-0 sm:p-4 backdrop-blur-sm"
                    role="presentation"
                    onClick={() => setSelectedCardId(null)}
                  >
                    <div
                      role="dialog"
                      aria-modal="true"
                      aria-label={`تفاصيل تطبيق ${card.appName}`}
                      className="relative w-full max-w-2xl max-h-[94dvh] overflow-y-auto rounded-t-3xl sm:rounded-3xl border border-slate-700 bg-slate-950 p-3 sm:p-5 shadow-2xl"
                      onClick={(event) => event.stopPropagation()}
                    >
                      <div className="sticky top-0 z-10 -mx-1 -mt-1 mb-3 flex items-center justify-between gap-3 border-b border-slate-800 bg-slate-950/95 px-1 pb-3 pt-1 backdrop-blur">
                        <div className="flex min-w-0 items-center gap-2">
                          <AppImage
                            src={card.appIcon}
                            alt={card.appName}
                            appId={card.id}
                            imageSource="card_grid"
                            fallbackType="app"
                            enableLightbox={false}
                            containerClassName="h-9 w-9 shrink-0 rounded-xl border border-slate-700 bg-slate-900 p-1"
                            className="h-full w-full rounded-lg object-contain"
                          />
                          <span className="truncate text-sm font-black text-white">{card.appName}</span>
                        </div>
                        <button
                          type="button"
                          onClick={() => setSelectedCardId(null)}
                          aria-label="إغلاق التفاصيل"
                          className="shrink-0 rounded-xl border border-slate-700 bg-slate-900 p-2 text-slate-300 hover:bg-slate-800 hover:text-white"
                        >
                          <X className="h-4 w-4" />
                        </button>
                      </div>
                      {(isAdmin || hasStaffPermission('manage_cards')) && (
                        <div className="mx-auto mb-3 grid w-full max-w-xl grid-cols-1 gap-3 rounded-2xl border border-amber-500/30 bg-slate-900 p-3 sm:grid-cols-2">
                          <label className="flex flex-col gap-1 text-[11px] font-bold text-slate-300">
                            نمط الإطار
                            <select value={card.frameStyle || 'none'} onChange={(event) => void setCardFrame(card.id, event.target.value, card.frameScope || 'both', card.frameColor || '#fbbf24', card.frameThickness || 2)} className="rounded-xl border border-slate-700 bg-slate-950 px-3 py-2 text-xs text-white outline-none focus:border-amber-400">
                              <option value="none">بدون إطار</option><option value="gold">ذهبي ملكي</option><option value="royal">بنفسجي ملكي</option><option value="neon">نيون سماوي</option><option value="emerald">زمردي</option><option value="ruby">ياقوتي</option><option value="double">إطار مزدوج</option>
                            </select>
                          </label>
                          <label className="flex flex-col gap-1 text-[11px] font-bold text-slate-300">
                            مكان ظهور الإطار
                            <select value={card.frameScope || 'both'} onChange={(event) => void setCardFrame(card.id, card.frameStyle || 'none', event.target.value, card.frameColor || '#fbbf24', card.frameThickness || 2)} className="rounded-xl border border-slate-700 bg-slate-950 px-3 py-2 text-xs text-white outline-none focus:border-amber-400">
                              <option value="compact">البطاقة المصغرة فقط</option><option value="details">بعد فتح التفاصيل فقط</option><option value="both">في الموضعين معاً</option>
                            </select>
                          </label>
                          <label className="flex items-center justify-between gap-3 rounded-xl border border-slate-700 bg-slate-950 px-3 py-2 text-[11px] font-bold text-slate-300">
                            لون الإطار <input type="color" value={card.frameColor || '#fbbf24'} onChange={(event) => void setCardFrame(card.id, card.frameStyle || 'none', card.frameScope || 'both', event.target.value, card.frameThickness || 2)} className="h-8 w-12 cursor-pointer rounded bg-transparent" />
                          </label>
                          <label className="flex flex-col gap-2 text-[11px] font-bold text-slate-300">
                            سماكة الإطار: {card.frameThickness || 2}px
                            <input type="range" min="1" max="8" step="1" value={card.frameThickness || 2} onChange={(event) => void setCardFrame(card.id, card.frameStyle || 'none', card.frameScope || 'both', card.frameColor || '#fbbf24', Number(event.target.value))} className="w-full accent-amber-400" />
                          </label>
                          <p className="text-[10px] leading-relaxed text-slate-500 sm:col-span-2">تُحفظ التعديلات وتظهر لجميع المستخدمين. يمكنك اختيار إطار مزدوج وتحديد لونه وسماكته من 1 إلى 8 بكسل.</p>
                        </div>
                      )}
                      <div className="mx-auto w-full max-w-xl">
                                      <div
                style={getCardFrameStyle(card, 'details')}
                className={`rounded-3xl border p-5 flex flex-col gap-4 transition-all duration-200 ${
                  isDarkened
                    ? 'opacity-65 grayscale-[40%] border-amber-500/40 bg-slate-900/60'
                    : card.isPinned
                      ? 'border-indigo-500/60 bg-gradient-to-br from-slate-900 to-indigo-950/35 shadow-xl'
                      : 'border-slate-800 bg-slate-900 hover:border-slate-700 shadow-lg'
                }`}
              >
                {/* Top Status & Pin Row */}
                <div className="flex items-center justify-between gap-2 flex-wrap">
                  <span
                    className={`inline-flex items-center gap-1 rounded-full px-2.5 py-1 text-[11px] font-black border ${statusInfo.className}`}
                  >
                    {isDarkened ? (
                      <EyeOff className="w-3 h-3 shrink-0" />
                    ) : card.status === 'completed' ? (
                      <CheckCircle2 className="w-3 h-3 shrink-0" />
                    ) : (
                      <Clock3 className="w-3 h-3 shrink-0" />
                    )}
                    <span>{statusInfo.label}</span>
                  </span>

                  <div className="flex items-center gap-1.5">
                    {card.isPinned && (
                      <span className="inline-flex items-center gap-1 px-2 py-0.5 rounded-full bg-indigo-500/20 text-indigo-300 border border-indigo-500/35 text-[10px] font-bold">
                        <Pin className="w-2.5 h-2.5" />
                        <span>مثبت</span>
                      </span>
                    )}
                    {isMine && (
                      <span className="px-2 py-0.5 rounded-full bg-emerald-500/15 text-emerald-300 border border-emerald-500/35 text-[10px] font-black">
                        تطبيقك
                      </span>
                    )}
                  </div>
                </div>

                {/* App Header */}
                <div className="flex items-center gap-3.5 min-w-0">
                  <AppImage
                    src={card.appIcon}
                    alt={card.appName}
                    appId={card.id}
                    imageSource="card_grid"
                    fallbackType="app"
                    enableLightbox={false}
                    containerClassName="w-16 h-16 rounded-2xl shrink-0 bg-slate-950 border border-slate-800 p-1"
                    className="w-full h-full object-contain rounded-xl"
                  />
                  <div className="min-w-0 flex-1 space-y-1">
                    <h3 className="text-sm font-black text-white truncate">{card.appName}</h3>
                    {card.packageName && (
                      <p
                        className="text-[10px] font-mono text-slate-400 truncate bg-slate-950/80 border border-slate-800 rounded-lg px-2 py-0.5 inline-block max-w-full"
                        dir="ltr"
                      >
                        {card.packageName}
                      </p>
                    )}
                  </div>
                </div>

                {/* Owner Info & Trust Badges */}
                <div className="flex items-center justify-between gap-2 rounded-2xl bg-slate-950/70 border border-slate-800/80 p-2.5">
                  <div className="flex items-center gap-2 min-w-0">
                    <AppImage
                      src={ownerProfile?.avatarUrl || card.ownerAvatar}
                      alt={card.ownerName}
                      fallbackType="avatar"
                      enableLightbox={false}
                      containerClassName="w-8 h-8 rounded-xl shrink-0"
                      className="w-full h-full rounded-xl object-cover"
                    />
                    <div className="min-w-0">
                      <div className="flex items-center gap-1 flex-wrap">
                        <span className="text-xs font-bold text-slate-100 truncate max-w-[110px]">
                          {ownerProfile?.name || card.ownerName}
                        </span>
                        <UserBadgesInline
                          isVerifiedBadge={ownerProfile?.isVerifiedBadge}
                          staffRole={ownerProfile?.staffRole}
                          userBadges={ownerProfile?.userBadges}
                          compact
                        />
                      </div>
                      <p className="text-[10px] text-slate-400">
                        {trust.tierLabel}
                        {(ownerProfile?.negativeNotesCount ?? 0) > 0 && (
                          <span className="text-rose-400 font-bold mr-1.5">
                            • {ownerProfile?.negativeNotesCount} ملاحظة سلبية
                          </span>
                        )}
                      </p>
                    </div>
                  </div>
                </div>

                {/* Star Rewards Breakdown */}
                <div className="rounded-2xl border border-amber-500/25 bg-amber-500/10 p-3 space-y-1 text-xs">
                  <div className="flex items-center justify-between font-black text-amber-200">
                    <span className="inline-flex items-center gap-1">
                      <Star className="w-3.5 h-3.5 text-amber-400 fill-amber-400" />
                      <span>إجمالي مكافآت الإثباتات المحتملة</span>
                    </span>
                    <span className="tabular-nums">+{card.rewardStarsSnapshot} ⭐</span>
                  </div>
                  <p className="text-[10px] text-amber-200/80 tabular-nums">
                    إثبات التثبيت والاختبار الأول +{card.downloadRewardSnapshot}⭐ + يومي +{card.dailyRewardSnapshot}⭐ ×{' '}
                    {card.maxDailyDays} يوماً
                  </p>
                  <p className="text-[10px] text-amber-100/75 leading-relaxed">
                    تُصرف نجمتان عند قبول إثبات التثبيت الأول (التنزيل + الاختبار)، ثم نجمة لكل إثبات يومي مقبول؛ والمكافآت ليست دفعة مسبقة.
                  </p>
                </div>

                {currentUser?.id === card.ownerId && (
                  <div className="rounded-xl border border-amber-500/25 bg-amber-950/20 px-3 py-2 text-[10px] text-amber-100/90 space-y-1">
                    <div className="flex items-center justify-between gap-2">
                      <span className="font-bold">رصيد هذه البطاقة المخصص</span>
                      <span className="font-black tabular-nums">
                        {card.cardStarAvailableStars ?? 0} متاح · {card.cardStarReservedStars ?? 0} محجوز ⭐
                      </span>
                    </div>
                    <p className="text-amber-200/75 leading-relaxed">
                      تُستهلك نجوم البطاقة أولاً، وبعد نفادها يُستخدم رصيدك العام. لا تنتقل نجوم هذه البطاقة إلى بطاقاتك الأخرى.
                    </p>
                  </div>
                )}

                {/* Insufficient Balance Grace Warning */}
                {isInsufficient && (
                  <div className="rounded-2xl border border-amber-500/40 bg-amber-950/40 p-3 text-[11px] text-amber-200 leading-relaxed">
                    <p className="font-black text-amber-300 mb-0.5">
                      البطاقة معتمة مؤقتاً لنقص رصيد صاحب التطبيق
                    </p>
                    <p>
                      تدخل البطاقة مهلة {starSettings.graceDaysBeforeCardDelete} أيام لتوفير الرصيد
                      أو اختبار تطبيقات أخرى، وإلا تُحذف تلقائياً وتُقيّد مخالفة على المالك.
                    </p>
                  </div>
                )}

                {/* Testers & Links Lock Indicator */}
                <div className="flex items-center justify-between text-[11px] text-slate-400 px-1">
                  <span className="inline-flex items-center gap-1 tabular-nums">
                    <Users className="w-3.5 h-3.5 text-indigo-400" />
                    <span>
                      {card.joinedTestersCount} مختبراً ({card.completedTestersCount} مكتمل)
                    </span>
                  </span>
                  <span className="inline-flex items-center gap-1">
                    {myTask || isMine ? (
                      <>
                        <CheckCircle2 className="w-3.5 h-3.5 text-emerald-400" />
                        <span className="text-emerald-300 font-bold">الروابط مفعّلة لك</span>
                      </>
                    ) : (
                      <>
                        <Lock className="w-3.5 h-3.5 text-slate-500" />
                        <span>تُفتح الروابط عند البدء</span>
                      </>
                    )}
                  </span>
                </div>

                {isMine && editingCardId === card.id && (
                  <form
                    onSubmit={(event) => { event.preventDefault(); void handleSaveCardEdits(card.id); }}
                    className="mb-3 grid grid-cols-1 gap-2 rounded-2xl border border-purple-500/30 bg-slate-950 p-3"
                  >
                    <p className="text-xs font-black text-purple-200">تعديل بيانات بطاقتك</p>
                    <input value={editAppName} onChange={(event) => setEditAppName(event.target.value)} required maxLength={100} placeholder="اسم التطبيق" className="w-full rounded-xl border border-slate-700 bg-slate-900 px-3 py-2 text-xs text-white" />
                    <input value={editAppIcon} onChange={(event) => setEditAppIcon(event.target.value)} required placeholder="رابط أيقونة التطبيق" className="w-full rounded-xl border border-slate-700 bg-slate-900 px-3 py-2 text-xs text-white" />
                    <input value={editGroupUrl} onChange={(event) => setEditGroupUrl(event.target.value)} required placeholder="رابط مجموعة Google" className="w-full rounded-xl border border-slate-700 bg-slate-900 px-3 py-2 text-xs text-white" />
                    <input value={editOptInUrl} onChange={(event) => setEditOptInUrl(event.target.value)} required placeholder="رابط التسجيل (Opt-in)" className="w-full rounded-xl border border-slate-700 bg-slate-900 px-3 py-2 text-xs text-white" />
                    <input value={editDownloadUrl} onChange={(event) => setEditDownloadUrl(event.target.value)} required placeholder="رابط Google Play" className="w-full rounded-xl border border-slate-700 bg-slate-900 px-3 py-2 text-xs text-white" />
                    <input value={editPackageName} onChange={(event) => setEditPackageName(event.target.value)} placeholder="اسم الحزمة (اختياري)" className="w-full rounded-xl border border-slate-700 bg-slate-900 px-3 py-2 text-xs text-white" />
                    <div className="flex gap-2">
                      <button type="submit" className="flex-1 rounded-xl bg-purple-600 px-3 py-2 text-xs font-black text-white hover:bg-purple-500">حفظ التعديلات</button>
                      <button type="button" onClick={() => setEditingCardId(null)} className="rounded-xl bg-slate-800 px-3 py-2 text-xs font-bold text-slate-300">إلغاء</button>
                    </div>
                  </form>
                )}

                {/* Card Bottom CTA */}
                <div className="mt-auto pt-2 border-t border-slate-800/80 flex items-center gap-2">
                  {(isAdmin || hasStaffPermission('manage_cards')) && (
                    <button
                      type="button"
                      onClick={() => void setCardHidden(card.id, !card.isHidden)}
                      className={`shrink-0 rounded-xl border px-3 py-2 text-[11px] font-black transition-colors ${card.isHidden ? 'border-emerald-500/40 bg-emerald-500/10 text-emerald-300 hover:bg-emerald-500/20' : 'border-amber-500/40 bg-amber-500/10 text-amber-300 hover:bg-amber-500/20'}`}
                      title={card.isHidden ? 'إظهار البطاقة للمستخدمين' : 'إخفاء البطاقة عن المستخدمين'}
                    >
                      {card.isHidden ? 'إظهار' : 'إخفاء'}
                    </button>
                  )}
                  {!isMine && (isAdmin || hasStaffPermission('manage_cards')) && (
                    confirmDeleteCardId === card.id ? (
                      <div className="flex shrink-0 items-center gap-1">
                        <button type="button" disabled={deletingCardId === card.id} onClick={() => void handleDeleteOwnCard(card.id)} className="rounded-xl bg-rose-600 px-2.5 py-2 text-[11px] font-black text-white disabled:opacity-50">
                          {deletingCardId === card.id ? '...' : 'تأكيد الحذف'}
                        </button>
                        <button type="button" onClick={() => setConfirmDeleteCardId(null)} className="rounded-xl bg-slate-800 px-2 py-2 text-[11px] font-bold text-slate-300">
                          إلغاء
                        </button>
                      </div>
                    ) : (
                      <button type="button" onClick={() => setConfirmDeleteCardId(card.id)} className="shrink-0 rounded-xl border border-rose-500/40 bg-rose-500/10 px-3 py-2 text-[11px] font-black text-rose-300 hover:bg-rose-500/20" title="حذف البطاقة نهائياً">
                        حذف
                      </button>
                    )
                  )}
                  {isMine ? (
                    <>
                      <button
                        type="button"
                        onClick={() => {
                          setEditAppName(card.appName);
                          setEditAppIcon(card.appIcon);
                          setEditGroupUrl(card.groupUrl);
                          setEditOptInUrl(card.webOptInUrl);
                          setEditDownloadUrl(card.downloadUrl);
                          setEditPackageName(card.packageName || '');
                          setEditingCardId(card.id);
                        }}
                        className="shrink-0 rounded-2xl border border-sky-500/35 bg-sky-500/10 px-3 py-2.5 text-[11px] font-black text-sky-300 hover:bg-sky-500/20"
                      >
                        تعديل
                      </button>
                      <button
                        type="button"
                        onClick={() => openTestingWorkspace({ tab: 'incoming' })}
                        className="flex-1 py-2.5 px-3 rounded-2xl bg-purple-600 hover:bg-purple-500 text-white text-xs font-black inline-flex items-center justify-center gap-1.5 transition-colors"
                      >
                        <ClipboardCheck className="w-4 h-4 shrink-0" />
                        <span>مراجعة إثباتات تطبيقي</span>
                      </button>

                      {confirmDeleteCardId === card.id ? (
                        <div className="flex items-center gap-1 shrink-0">
                          <button
                            type="button"
                            disabled={deletingCardId === card.id}
                            onClick={() => void handleDeleteOwnCard(card.id)}
                            className="px-2.5 py-2.5 rounded-2xl bg-rose-600 hover:bg-rose-500 text-white text-[11px] font-black disabled:opacity-50"
                          >
                            {deletingCardId === card.id ? '...' : 'تأكيد'}
                          </button>
                          <button
                            type="button"
                            onClick={() => setConfirmDeleteCardId(null)}
                            className="px-2 py-2.5 rounded-2xl bg-slate-800 hover:bg-slate-700 text-slate-300 text-[11px] font-bold"
                          >
                            إلغاء
                          </button>
                        </div>
                      ) : (
                        <button
                          type="button"
                          onClick={() => setConfirmDeleteCardId(card.id)}
                          className="p-2.5 rounded-2xl bg-rose-600/15 hover:bg-rose-600 text-rose-300 hover:text-white border border-rose-500/35 transition-colors shrink-0"
                          title="حذف التطبيق"
                        >
                          <Trash2 className="w-4 h-4" />
                        </button>
                      )}
                    </>
                  ) : myTask ? (
                    <button
                      type="button"
                      onClick={() =>
                        openTestingWorkspace({ tab: 'tester', taskId: myTask.id })
                      }
                      className="w-full py-2.5 px-4 rounded-2xl bg-emerald-500 hover:bg-emerald-400 text-slate-950 text-xs font-black inline-flex items-center justify-center gap-2 transition-colors"
                    >
                      <ClipboardCheck className="w-4 h-4 shrink-0" />
                      <span className="tabular-nums">
                        متابعة الاختبار اليومي ({myTask.daysCompleted}/{myTask.targetDays})
                      </span>
                    </button>
                  ) : isDarkened ? (
                    <button
                      type="button"
                      disabled
                      className="w-full py-2.5 px-4 rounded-2xl bg-slate-800 text-slate-400 text-xs font-bold cursor-not-allowed border border-slate-700"
                    >
                      {isInsufficient
                        ? 'غير متاحة حالياً — رصيد المالك غير كافٍ'
                        : isSuspended
                          ? 'البطاقة موقوفة مؤقتاً'
                          : 'محذوفة بسبب المخالفات'}
                    </button>
                  ) : (
                    <button
                      type="button"
                      disabled={isStarting || Boolean(wallet?.isFrozen)}
                      onClick={() => void handleStartTesting(card.id)}
                      className="w-full py-2.5 px-4 rounded-2xl bg-purple-600 hover:bg-purple-500 text-white text-xs font-black inline-flex items-center justify-center gap-2 transition-colors disabled:opacity-50"
                    >
                      {isStarting ? (
                        <>
                          <Loader2 className="w-4 h-4 animate-spin shrink-0" />
                          <span>جارٍ حجز النجوم وبدء المهمة...</span>
                        </>
                      ) : wallet?.isFrozen ? (
                        <span>الحساب مجمد — لا يمكن بدء اختبارات</span>
                      ) : (
                        <>
                          <Star className="w-4 h-4 text-amber-300 fill-amber-300 shrink-0" />
                          <span>ابدأ الاختبار واربح حتى +{card.rewardStarsSnapshot} ⭐</span>
                        </>
                      )}
                    </button>
                  )}
                </div>
              </div>
                      </div>
                    </div>
                  </div>
                )}
              </React.Fragment>
            );
          })}
        </div>
      )}

      {/* FAQ Section Updated for Individual Star System */}
      <details className="group bg-slate-900/60 border border-slate-800 rounded-2xl overflow-hidden">
        <summary className="list-none [&::-webkit-details-marker]:hidden cursor-pointer select-none flex items-center justify-between gap-3 px-5 py-3.5 text-sm font-bold text-slate-200 hover:bg-slate-800/40 transition-colors">
          <span className="truncate">عن منصة TestHub والأسئلة الشائعة للمطورين والمختبرين</span>
          <ChevronDown className="h-4 w-4 shrink-0 text-slate-400 transition-transform duration-200 group-open:rotate-180" />
        </summary>

        <div className="border-t border-slate-800/80 px-5 py-5 space-y-5">
          <div className="space-y-1">
            <h2 className="text-base sm:text-lg font-extrabold text-slate-100">
              كيف يعمل نظام الاختبار الفردي القائم على النجوم في TestHub؟
            </h2>
            <p className="text-xs sm:text-sm text-slate-400 leading-relaxed">
              تتيح منصة TestHub لكل مطور نشر تطبيقاته بشكل مستقل والحصول على مختبرين حقيقيين عبر
              اقتصاد نجوم شفاف وآمن دون انتظار اكتمال مجموعات مغلقة.
            </p>
          </div>

          <dl className="grid grid-cols-1 md:grid-cols-2 gap-x-8 gap-y-4">
            <div className="space-y-1">
              <dt className="text-sm font-bold text-slate-100">
                كيف أكسب النجوم عند نشر تطبيقي أو اختبار تطبيقات الآخرين؟
              </dt>
              <dd className="text-xs sm:text-sm text-slate-400 leading-relaxed">
                تحصل فور نشر أي تطبيق على +{starSettings.publishRewardStars} ⭐، وعند اختبار تطبيقات
                زملائك تكسب +{starSettings.downloadProofRewardStars} ⭐ لإثبات التثبيت الأول (التنزيل والاختبار) و+
                {starSettings.dailyProofRewardStars} ⭐ لكل إثبات يومي مقبول مرة كل 24 ساعة لمدة{' '}
                {starSettings.testingDurationDays} يوماً، إضافةً لمكافأة التزام +
                {starSettings.commitmentBonusStars} ⭐ عند الإتمام بلا مخالفات.
              </dd>
            </div>

            <div className="space-y-1">
              <dt className="text-sm font-bold text-slate-100">
                كيف يضمن الحجز المؤقت (Escrow) حقوق المختبر وصاحب التطبيق؟
              </dt>
              <dd className="text-xs sm:text-sm text-slate-400 leading-relaxed">
                عند ضغط المختبر «ابدأ الاختبار»، تُحجز مكافأة الـ {starSettings.testingDurationDays}{' '}
                يوماً من رصيد المالك في الخادم، ولا تُصرف إلا بعد قبول إثبات التنزيل والإثباتات
                اليومية. وإذا تغيّب المختبر عن يوم نشط تُسجّل مخالفة وتُحوّل غرامة{' '}
                {starSettings.missedDayPenaltyStars} ⭐ لصاحب التطبيق.
              </dd>
            </div>

            <div className="space-y-1">
              <dt className="text-sm font-bold text-slate-100">
                ما هي خطوات اختبار أي تطبيق؟
              </dt>
              <dd className="text-xs sm:text-sm text-slate-400 leading-relaxed">
                ينضم المختبر أولاً إلى Google Group، ثم يسجل في رابط Opt-in، ثم يحمّل التطبيق من
                Google Play ويرفع لقطة شاشة إثبات التنزيل. بعد قبولها تفتح لقطات الشاشة اليومية
                لمدة {starSettings.testingDurationDays} يوماً.
              </dd>
            </div>

            <div className="space-y-1">
              <dt className="text-sm font-bold text-slate-100">
                ماذا يحدث عند نفاد رصيد النجوم أو تكرار المخالفات؟
              </dt>
              <dd className="text-xs sm:text-sm text-slate-400 leading-relaxed">
                تتحول بطاقة المالك إلى «غير متاحة لنقص الرصيد» لمدة{' '}
                {starSettings.graceDaysBeforeCardDelete} أيام مهلة لشحن رصيده باختبار التطبيقات قبل
                حذف البطاقة. وتؤدي أكثر من {starSettings.maxViolationsBeforeFreeze} مخالفات إلى تجميد
                الحساب مؤقتاً حتى مراجعة الإدارة.
              </dd>
            </div>
          </dl>
        </div>
      </details>

      {/* Compact Testing Guide Pill Button below FAQ & above Footer */}
      <div className="flex justify-center mt-3 mb-4">
        <a
          id="btnTestWay"
          href="https://whatsapp.com/channel/0029Vb9l4tiLdQefaeOELs0J"
          target="_blank"
          rel="noopener noreferrer"
          className="mx-auto inline-flex items-center justify-center gap-2 rounded-full bg-slate-900/80 hover:bg-slate-800/90 backdrop-blur-sm border border-purple-500/40 hover:border-purple-400 px-4 py-2 text-xs sm:text-sm font-bold text-slate-200 hover:text-white shadow-sm shadow-purple-500/10 hover:shadow-purple-500/20 transition-all duration-200 cursor-pointer focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-purple-400 focus-visible:ring-offset-2 focus-visible:ring-offset-slate-950"
        >
          <BookOpen className="h-3.5 w-3.5 text-purple-400 shrink-0" />
          <span>دليل وطريقة الاختبار</span>
        </a>
      </div>
    </section>
  );
};