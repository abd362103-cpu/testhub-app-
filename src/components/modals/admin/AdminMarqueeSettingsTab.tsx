import React, { useEffect, useState } from 'react';
import { AlertCircle, Megaphone, RotateCcw, Save } from 'lucide-react';
import { useApp } from '../../../context/AppContext';
import { AnnouncementMarquee } from '../../layout/AnnouncementMarquee';
import { AnnouncementMarqueeSettings } from '../../../types';
import {
  ANNOUNCEMENT_MARQUEE_MAX_LENGTH,
  DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS,
} from '../../../services/supabaseDataService';

export const AdminMarqueeSettingsTab: React.FC = () => {
  const {
    announcementMarqueeSettings,
    saveAnnouncementMarqueeSettings,
    resetAnnouncementMarqueeSettings,
  } = useApp();

  const [draftMarquee, setDraftMarquee] = useState<AnnouncementMarqueeSettings>(
    announcementMarqueeSettings || DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS
  );
  const [isSavingMarquee, setIsSavingMarquee] = useState<boolean>(false);
  const [marqueeSaveError, setMarqueeSaveError] = useState<string | null>(null);

  useEffect(() => {
    setDraftMarquee(announcementMarqueeSettings || DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS);
  }, [announcementMarqueeSettings]);

  return (
    <section className="space-y-5 rounded-2xl border border-slate-800 bg-slate-950/60 p-4 sm:p-5">
      <div className="flex flex-wrap items-center justify-between gap-3 border-b border-slate-800 pb-3">
        <div className="flex items-center gap-2.5">
          <div className="w-9 h-9 rounded-xl bg-indigo-500/15 text-indigo-400 border border-indigo-500/30 flex items-center justify-center">
            <Megaphone className="w-4 h-4" />
          </div>
          <div>
            <h4 className="text-sm font-black text-white">إدارة شريط الإعلانات المتحرك</h4>
            <p className="text-[11px] text-slate-400">
              التحكم الكامل في إظهار الشريط ونصه وألوانه وحدوده وسرعة حركته لجميع المستخدمين
            </p>
          </div>
        </div>

        {/* 1. Enable / Disable Toggle */}
        <button
          type="button"
          role="switch"
          aria-checked={draftMarquee.isEnabled}
          aria-label="تفعيل شريط الإعلانات"
          onClick={() => {
            setMarqueeSaveError(null);
            setDraftMarquee((prev) => ({ ...prev, isEnabled: !prev.isEnabled }));
          }}
          className={`flex items-center gap-2.5 rounded-xl border px-3 py-2 text-xs font-bold transition-colors ${
            draftMarquee.isEnabled
              ? 'border-emerald-500/40 bg-emerald-500/15 text-emerald-300'
              : 'border-slate-700 bg-slate-900 text-slate-300'
          }`}
        >
          <span>{draftMarquee.isEnabled ? 'مفعّل للمستخدمين' : 'مخفي عن المستخدمين'}</span>
          <span
            dir="ltr"
            className={`relative inline-flex h-5 w-9 shrink-0 items-center rounded-full px-0.5 transition-colors ${
              draftMarquee.isEnabled ? 'bg-emerald-500' : 'bg-slate-700'
            }`}
          >
            <span
              className={`inline-block h-4 w-4 rounded-full bg-white shadow-xs transition-transform ${
                draftMarquee.isEnabled ? 'translate-x-4' : 'translate-x-0'
              }`}
            />
          </span>
        </button>
      </div>

      {/* 2. Marquee Text Input */}
      <div className="space-y-1.5">
        <div className="flex items-center justify-between text-xs">
          <label htmlFor="marquee-text-input" className="font-bold text-slate-200">
            نص الإعلان (يدعم العربية والإنجليزية)
          </label>
          <span
            className={`font-mono text-[11px] ${
              draftMarquee.text.length >= ANNOUNCEMENT_MARQUEE_MAX_LENGTH
                ? 'text-amber-400 font-bold'
                : 'text-slate-400'
            }`}
            dir="ltr"
          >
            {draftMarquee.text.length}/{ANNOUNCEMENT_MARQUEE_MAX_LENGTH}
          </span>
        </div>
        <textarea
          id="marquee-text-input"
          rows={2}
          maxLength={ANNOUNCEMENT_MARQUEE_MAX_LENGTH}
          dir="auto"
          value={draftMarquee.text}
          onChange={(e) => {
            setMarqueeSaveError(null);
            setDraftMarquee((prev) => ({
              ...prev,
              text: e.target.value.slice(0, ANNOUNCEMENT_MARQUEE_MAX_LENGTH),
            }));
          }}
          placeholder="اكتب نص الإعلان هنا... مثال: مرحباً بكم في TestHub — يرجى رفع الإثبات اليومي قبل نهاية اليوم."
          className="w-full rounded-2xl border border-slate-700 bg-slate-900 px-3.5 py-2.5 text-xs sm:text-sm text-white placeholder-slate-500 outline-none focus:border-indigo-500 focus:ring-2 focus:ring-indigo-500/20 resize-y"
        />
        <p className="text-[11px] text-slate-400">
          عند إيقاف التفعيل أو ترك النص فارغاً يختفي الشريط تماماً عن المستخدمين دون مسح إعداداتك المحفوظة.
        </p>
      </div>

      {/* 3, 4, 5. Color Pickers */}
      <div className="grid grid-cols-1 sm:grid-cols-3 gap-3.5">
        <div className="space-y-1.5">
          <label className="block text-xs font-bold text-slate-200">لون النص</label>
          <label className="flex items-center gap-2.5 rounded-xl border border-slate-700 bg-slate-900 px-3 py-2 cursor-pointer hover:border-slate-600 transition-colors">
            <input
              type="color"
              value={draftMarquee.textColor}
              onChange={(e) =>
                setDraftMarquee((prev) => ({ ...prev, textColor: e.target.value }))
              }
              className="h-7 w-8 cursor-pointer rounded border-0 bg-transparent p-0"
              aria-label="لون نص شريط الإعلانات"
            />
            <span className="text-xs font-mono text-slate-200 uppercase" dir="ltr">
              {draftMarquee.textColor}
            </span>
          </label>
        </div>

        <div className="space-y-1.5">
          <label className="block text-xs font-bold text-slate-200">لون خلفية الشريط</label>
          <label className="flex items-center gap-2.5 rounded-xl border border-slate-700 bg-slate-900 px-3 py-2 cursor-pointer hover:border-slate-600 transition-colors">
            <input
              type="color"
              value={draftMarquee.backgroundColor}
              onChange={(e) =>
                setDraftMarquee((prev) => ({ ...prev, backgroundColor: e.target.value }))
              }
              className="h-7 w-8 cursor-pointer rounded border-0 bg-transparent p-0"
              aria-label="لون خلفية شريط الإعلانات"
            />
            <span className="text-xs font-mono text-slate-200 uppercase" dir="ltr">
              {draftMarquee.backgroundColor}
            </span>
          </label>
        </div>

        <div className="space-y-1.5">
          <label className="block text-xs font-bold text-slate-200">لون إطار الشريط</label>
          <label className="flex items-center gap-2.5 rounded-xl border border-slate-700 bg-slate-900 px-3 py-2 cursor-pointer hover:border-slate-600 transition-colors">
            <input
              type="color"
              value={draftMarquee.borderColor}
              onChange={(e) =>
                setDraftMarquee((prev) => ({ ...prev, borderColor: e.target.value }))
              }
              className="h-7 w-8 cursor-pointer rounded border-0 bg-transparent p-0"
              aria-label="لون إطار شريط الإعلانات"
            />
            <span className="text-xs font-mono text-slate-200 uppercase" dir="ltr">
              {draftMarquee.borderColor}
            </span>
          </label>
        </div>
      </div>

      {/* 6 & 7. Border Width & Speed Sliders */}
      <div className="grid grid-cols-1 sm:grid-cols-2 gap-4 pt-1">
        <div className="space-y-2">
          <div className="flex items-center justify-between text-xs">
            <label htmlFor="marquee-border-width-slider" className="font-bold text-slate-200">
              سماكة الإطار
            </label>
            <span
              className="rounded-lg bg-slate-900 border border-slate-700 px-2.5 py-0.5 font-mono font-bold text-indigo-300"
              dir="ltr"
            >
              {draftMarquee.borderWidth === 0 ? '0px (بدون إطار)' : `${draftMarquee.borderWidth}px`}
            </span>
          </div>
          <input
            id="marquee-border-width-slider"
            type="range"
            min={0}
            max={6}
            step={1}
            value={draftMarquee.borderWidth}
            onChange={(e) =>
              setDraftMarquee((prev) => ({
                ...prev,
                borderWidth: Number(e.target.value),
              }))
            }
            className="w-full accent-indigo-500 cursor-pointer"
          />
          <div className="flex justify-between text-[10px] text-slate-500 font-mono" dir="ltr">
            <span>0px</span>
            <span>1px</span>
            <span>2px</span>
            <span>3px</span>
            <span>4px</span>
            <span>5px</span>
            <span>6px</span>
          </div>
        </div>

        <div className="space-y-2">
          <div className="flex items-center justify-between text-xs">
            <label htmlFor="marquee-duration-slider" className="font-bold text-slate-200">
              سرعة الحركة (مدة الدورة)
            </label>
            <span
              className="rounded-lg bg-slate-900 border border-slate-700 px-2.5 py-0.5 font-mono font-bold text-indigo-300"
              dir="ltr"
            >
              {draftMarquee.durationSeconds}s
            </span>
          </div>
          <input
            id="marquee-duration-slider"
            type="range"
            min={5}
            max={60}
            step={1}
            value={draftMarquee.durationSeconds}
            onChange={(e) =>
              setDraftMarquee((prev) => ({
                ...prev,
                durationSeconds: Number(e.target.value),
              }))
            }
            className="w-full accent-indigo-500 cursor-pointer"
          />
          <div className="flex justify-between text-[10px] text-slate-400">
            <span>أسرع (5 ثوانٍ)</span>
            <span>متوسط (20 ثانية)</span>
            <span>أبطأ (60 ثانية)</span>
          </div>
        </div>
      </div>

      {/* 8. Live Marquee Preview */}
      <div className="space-y-2">
        <div className="flex items-center justify-between gap-2">
          <span className="text-xs font-bold text-slate-200">
            معاينة مباشرة للشريط المتحرك (من اليسار إلى اليمين)
          </span>
          {!draftMarquee.isEnabled && (
            <span className="text-[10px] font-bold px-2 py-0.5 rounded-full bg-slate-800 text-slate-400 border border-slate-700">
              مخفي حالياً عن المستخدمين
            </span>
          )}
        </div>
        <div className="rounded-2xl bg-slate-900 p-3 sm:p-4 border border-slate-800">
          <AnnouncementMarquee settings={draftMarquee} isPreview />
        </div>
      </div>

      {marqueeSaveError && (
        <div
          role="alert"
          className="flex items-start gap-2 rounded-xl border border-rose-500/40 bg-rose-950/40 px-3.5 py-2.5 text-xs text-rose-200"
        >
          <AlertCircle className="w-4 h-4 text-rose-400 shrink-0 mt-0.5" />
          <span>{marqueeSaveError}</span>
        </div>
      )}

      {/* 9. Save & Reset Buttons */}
      <div className="flex flex-wrap items-center gap-2.5 pt-1">
        <button
          type="button"
          disabled={isSavingMarquee}
          onClick={async () => {
            if (isSavingMarquee) return;
            setMarqueeSaveError(null);
            setIsSavingMarquee(true);
            try {
              const saved = await saveAnnouncementMarqueeSettings(draftMarquee);
              setDraftMarquee(saved);
            } catch (err: unknown) {
              setMarqueeSaveError(
                err instanceof Error
                  ? err.message
                  : 'تعذر حفظ إعدادات شريط الإعلانات. يرجى المحاولة مرة أخرى.'
              );
            } finally {
              setIsSavingMarquee(false);
            }
          }}
          className="px-4 py-2 rounded-xl text-xs font-black bg-indigo-600 hover:bg-indigo-500 text-white inline-flex items-center gap-2 transition-colors disabled:opacity-50"
        >
          <Save className="w-4 h-4" />
          <span>{isSavingMarquee ? 'جارٍ الحفظ...' : 'حفظ الإعدادات'}</span>
        </button>

        <button
          type="button"
          disabled={isSavingMarquee}
          onClick={() => {
            setMarqueeSaveError(null);
            setDraftMarquee((prev) => ({
              ...prev,
              backgroundColor: DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS.backgroundColor,
              textColor: DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS.textColor,
              borderColor: DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS.borderColor,
              borderWidth: DEFAULT_ANNOUNCEMENT_MARQUEE_SETTINGS.borderWidth,
            }));
          }}
          className="px-4 py-2 rounded-xl text-xs font-bold bg-amber-400/15 hover:bg-amber-400/25 text-amber-300 border border-amber-400/35 inline-flex items-center gap-2 transition-colors disabled:opacity-50"
        >
          <span>تطبيق اللون الأصفر الواضح</span>
        </button>

        <button
          type="button"
          disabled={isSavingMarquee}
          onClick={async () => {
            if (isSavingMarquee) return;
            setMarqueeSaveError(null);
            setIsSavingMarquee(true);
            try {
              const savedDefaults = await resetAnnouncementMarqueeSettings();
              setDraftMarquee(savedDefaults);
            } catch (err: unknown) {
              setMarqueeSaveError(
                err instanceof Error
                  ? err.message
                  : 'تعذر استعادة الإعدادات الافتراضية. يرجى المحاولة مرة أخرى.'
              );
            } finally {
              setIsSavingMarquee(false);
            }
          }}
          className="px-4 py-2 rounded-xl text-xs font-bold bg-slate-800 hover:bg-slate-700 text-slate-200 border border-slate-700 inline-flex items-center gap-2 transition-colors disabled:opacity-50"
        >
          <RotateCcw className="w-4 h-4" />
          <span>استعادة الافتراضي</span>
        </button>
      </div>
    </section>
  );
};

export default AdminMarqueeSettingsTab;
