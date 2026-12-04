import React, { useEffect, useState, useCallback, useRef } from 'react';
import { useApp } from '../../context/AppContext';
import { NotificationItem } from '../../types';
import { CheckCircle2, AlertTriangle, Info, X, ShieldAlert } from 'lucide-react';

interface ToastItemProps {
  toast: NotificationItem;
  isLocal: boolean;
  onImmediateClose: (id: string, isLocal: boolean) => void;
  onAutoFadeComplete: (id: string, isLocal: boolean) => void;
}

const ToastItem: React.FC<ToastItemProps> = ({
  toast,
  isLocal,
  onImmediateClose,
  onAutoFadeComplete,
}) => {
  const [isEntered, setIsEntered] = useState(false);
  const [isFadingOut, setIsFadingOut] = useState(false);
  const autoFadeCompleteRef = useRef(onAutoFadeComplete);

  useEffect(() => {
    autoFadeCompleteRef.current = onAutoFadeComplete;
  }, [onAutoFadeComplete]);

  useEffect(() => {
    const enterFrame = requestAnimationFrame(() => {
      setIsEntered(true);
    });

    const fadeTimer = setTimeout(() => {
      setIsFadingOut(true);
    }, 3650);

    const removeTimer = setTimeout(() => {
      autoFadeCompleteRef.current(toast.id, isLocal);
    }, 4000);

    return () => {
      cancelAnimationFrame(enterFrame);
      clearTimeout(fadeTimer);
      clearTimeout(removeTimer);
    };
  }, [toast.id, isLocal]);

  const isUninstallWarning = toast.type === 'uninstall_warning';
  let Icon = Info;
  let borderClass =
    'border-indigo-500/35 bg-indigo-50/95 dark:bg-slate-900/95 text-indigo-900 dark:text-indigo-100';
  let iconColor = 'text-indigo-600 dark:text-indigo-400';

  if (toast.type === 'success') {
    Icon = CheckCircle2;
    borderClass =
      'border-emerald-500/35 bg-emerald-50/95 dark:bg-slate-900/95 text-emerald-950 dark:text-emerald-100';
    iconColor = 'text-emerald-600 dark:text-emerald-400';
  } else if (toast.type === 'warning') {
    Icon = AlertTriangle;
    borderClass =
      'border-amber-500/35 bg-amber-50/95 dark:bg-slate-900/95 text-amber-950 dark:text-amber-100';
    iconColor = 'text-amber-600 dark:text-amber-400';
  } else if (toast.type === 'error' || isUninstallWarning) {
    Icon = ShieldAlert;
    borderClass =
      'border-rose-500/50 bg-rose-100/95 dark:bg-rose-950/95 text-rose-950 dark:text-rose-100 shadow-rose-500/20';
    iconColor = 'text-rose-600 dark:text-rose-400';
  }

  const stateClasses =
    isEntered && !isFadingOut
      ? 'opacity-100 translate-y-0 pointer-events-auto'
      : 'opacity-0 -translate-y-3 pointer-events-none';

  return (
    <div
      role="status"
      aria-live="polite"
      className={`p-3.5 sm:p-4 rounded-2xl border shadow-2xl backdrop-blur-md transition-all duration-300 ease-out flex items-start gap-3 ${borderClass} ${stateClasses}`}
    >
      <Icon className={`w-5 h-5 shrink-0 mt-0.5 ${iconColor}`} />
      <div className="flex-1 min-w-0">
        <h5 className="text-xs font-black leading-tight">{toast.title}</h5>
        <p className="text-xs mt-1 leading-relaxed font-medium">{toast.message}</p>
      </div>
      <button
        type="button"
        aria-label="إغلاق التنبيه"
        onClick={() => onImmediateClose(toast.id, isLocal)}
        className="text-slate-400 hover:text-slate-200 hover:bg-slate-800/70 rounded-lg transition-colors p-1 shrink-0"
      >
        <X className="w-4 h-4" />
      </button>
    </div>
  );
};

export const ToastContainer: React.FC = () => {
  const { myNotifications, markNotificationsRead, localToasts, dismissLocalToast } = useApp();
  const [hiddenRemoteIds, setHiddenRemoteIds] = useState<Set<string>>(() => new Set());

  const handleAutoFadeComplete = useCallback(
    (id: string, isLocal: boolean) => {
      if (isLocal) {
        dismissLocalToast(id);
      } else {
        setHiddenRemoteIds((prev) => {
          if (prev.has(id)) return prev;
          const next = new Set(prev);
          next.add(id);
          return next;
        });
      }
    },
    [dismissLocalToast]
  );

  const handleImmediateClose = useCallback(
    (id: string, isLocal: boolean) => {
      if (isLocal) {
        dismissLocalToast(id);
      } else {
        // Hide immediately in UI and optimistically mark notifications as read before awaiting Supabase
        setHiddenRemoteIds((prev) => {
          const next = new Set(prev);
          next.add(id);
          return next;
        });
        void markNotificationsRead();
      }
    },
    [dismissLocalToast, markNotificationsRead]
  );

  // Show latest 3 unread notifications or local transient toasts (for guest/auth actions)
  const unreadToasts = [
    ...localToasts,
    ...myNotifications.filter((n) => !n.isRead && !hiddenRemoteIds.has(n.id)),
  ].slice(0, 3);

  if (unreadToasts.length === 0) return null;

  return (
    <div
      className="fixed top-4 left-1/2 -translate-x-1/2 z-[100] flex flex-col gap-2.5 max-w-sm w-[calc(100%-2rem)] pointer-events-none"
      dir="rtl"
    >
      {unreadToasts.map((toast) => (
        <ToastItem
          key={toast.id}
          toast={toast}
          isLocal={toast.id.startsWith('local_toast_')}
          onImmediateClose={handleImmediateClose}
          onAutoFadeComplete={handleAutoFadeComplete}
        />
      ))}
    </div>
  );
};