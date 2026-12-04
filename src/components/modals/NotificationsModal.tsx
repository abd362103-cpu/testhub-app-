import React from 'react';
import { useApp } from '../../context/AppContext';
import { X, Bell, CheckCircle2, Info, ShieldAlert, Rocket } from 'lucide-react';

export const NotificationsModal: React.FC = () => {
  const {
    isNotificationsModalOpen,
    setIsNotificationsModalOpen,
    myNotifications,
    markNotificationsRead,
  } = useApp();

  if (!isNotificationsModalOpen) return null;

  const handleClose = () => {
    void markNotificationsRead();
    setIsNotificationsModalOpen(false);
  };

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center p-4 bg-slate-950/75 backdrop-blur-sm overflow-y-auto"
      dir="rtl"
      onClick={handleClose}
    >
      <div
        className="bg-slate-900 rounded-3xl max-w-md w-full p-6 border border-slate-800 shadow-2xl relative my-8 text-white"
        onClick={(e) => e.stopPropagation()}
      >
        {/* Header */}
        <div className="flex items-center justify-between pb-4 border-b border-slate-800">
          <div className="flex items-center gap-2.5">
            <div className="p-2.5 rounded-2xl bg-indigo-950 text-indigo-400 border border-indigo-500/20">
              <Bell className="w-5 h-5" />
            </div>
            <div>
              <h3 className="text-base font-black text-white">الإشعارات والتنبيهات</h3>
              <p className="text-xs text-slate-400">
                تنبيهات الاختبارات الفردية ورصيد النجوم والإثباتات والمخالفات
              </p>
            </div>
          </div>

          <button
            type="button"
            onClick={handleClose}
            className="p-1.5 rounded-xl text-slate-400 hover:text-slate-200 hover:bg-slate-800"
          >
            <X className="w-5 h-5" />
          </button>
        </div>

        {/* Notifications List */}
        <div className="py-4 space-y-3 max-h-[60vh] overflow-y-auto pr-1">
          {myNotifications.map((notif) => {
            const isWarning = notif.type === 'uninstall_warning' || notif.type === 'error';
            const isDay14 =
              notif.title.includes('14') ||
              notif.message.includes('14 يوماً') ||
              notif.title.includes('مكافأة الالتزام');
            const isSuccess = notif.type === 'success';

            return (
              <div
                key={notif.id}
                className={`p-4 rounded-2xl border text-xs space-y-1.5 transition-all ${
                  isWarning
                    ? 'bg-rose-950/60 border-rose-800 text-rose-100 font-bold shadow-md'
                    : isDay14
                      ? 'bg-gradient-to-r from-amber-950/50 to-emerald-950/40 border-amber-700 text-slate-100 shadow-md ring-1 ring-amber-400/30'
                      : isSuccess
                        ? 'bg-emerald-950/40 border-emerald-800 text-emerald-100'
                        : 'bg-slate-800/60 border-slate-700 text-slate-200'
                }`}
              >
                <div className="flex items-center justify-between font-bold gap-2">
                  <div className="flex items-center gap-2 min-w-0">
                    {isWarning ? (
                      <ShieldAlert className="w-5 h-5 text-rose-400 shrink-0" />
                    ) : isDay14 ? (
                      <Rocket className="w-5 h-5 text-amber-400 shrink-0" />
                    ) : isSuccess ? (
                      <CheckCircle2 className="w-5 h-5 text-emerald-400 shrink-0" />
                    ) : (
                      <Info className="w-4 h-4 text-indigo-400 shrink-0" />
                    )}
                    <span
                      className={`truncate ${
                        isWarning
                          ? 'text-rose-200 font-black text-xs'
                          : isDay14
                            ? 'text-amber-300 font-black text-xs'
                            : 'font-bold'
                      }`}
                    >
                      {notif.title}
                    </span>
                  </div>

                  <span className="text-[10px] text-slate-400 font-normal shrink-0 tabular-nums">
                    {new Date(notif.createdAt).toLocaleTimeString('ar-SA', {
                      hour: '2-digit',
                      minute: '2-digit',
                    })}
                  </span>
                </div>

                <p
                  className={`text-[11px] leading-relaxed ${
                    isWarning
                      ? 'text-rose-200 font-bold p-2 rounded-xl bg-rose-950/80 border border-rose-800/80'
                      : 'text-slate-300'
                  }`}
                >
                  {notif.message}
                </p>
              </div>
            );
          })}

          {myNotifications.length === 0 && (
            <div className="py-8 text-center text-xs text-slate-400">لا توجد إشعارات سابقة.</div>
          )}
        </div>

        {/* Footer */}
        <div className="pt-3 border-t border-slate-800 flex justify-end">
          <button
            type="button"
            onClick={handleClose}
            className="px-4 py-2 rounded-xl text-xs font-bold text-white bg-indigo-600 hover:bg-indigo-700 whitespace-nowrap shrink-0"
          >
            تحديد الكل كمقروء وإغلاق
          </button>
        </div>
      </div>
    </div>
  );
};