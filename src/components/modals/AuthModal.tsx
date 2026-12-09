import React, { useState, useEffect, useRef } from 'react';
import { useApp } from '../../context/AppContext';
import { 
  X, 
  Mail, 
  Lock, 
  User, 
  CheckCircle2, 
  ShieldCheck, 
  Sparkles,
  Camera,
  KeyRound,
  Loader2,
  MailCheck,
  RefreshCw,
  AlertTriangle
} from 'lucide-react';
import { compressAndUploadImage, validateImageFile } from '../../services/imageService';
import { supabaseAuthService } from '../../services/supabaseAuthService';
import { AppImage } from '../common/AppImage';

export const AuthModal: React.FC = () => {
  const { 
    isAuthModalOpen, 
    setIsAuthModalOpen, 
    authStep, 
    setAuthStep, 
    pendingRegisterEmail,
    authFeedback,
    setAuthFeedback,
    registerUserWithEmail, 
    loginUserWithEmail, 
    resendVerificationEmail,
    checkEmailConfirmed,
    sendPasswordReset,
    updatePassword,
    saveUserProfile, 
    loginWithGoogle,
    recoverIdentityUsingKey,
    currentUser,
    addToast
  } = useApp();

  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [newPassword, setNewPassword] = useState('');
  const [confirmNewPassword, setConfirmNewPassword] = useState('');
  const [recoveryKey, setRecoveryKey] = useState('');
  const [name, setName] = useState(currentUser?.name || '');
  const [avatarFile, setAvatarFile] = useState<File | null>(null);
  const [avatarDataUrl, setAvatarDataUrl] = useState(currentUser?.avatarUrl || 'https://images.unsplash.com/photo-1534528741775-53994a69daeb?w=120&auto=format&fit=crop&q=80');
  const [loading, setLoading] = useState(false);
  const [resendLoading, setResendLoading] = useState(false);
  const [resendCooldown, setResendCooldown] = useState(0);
  const [uploadProgress, setUploadProgress] = useState(0);
  const previewObjectUrlRef = useRef<string | null>(null);

  const revokePreviewUrl = () => {
    if (previewObjectUrlRef.current) {
      URL.revokeObjectURL(previewObjectUrlRef.current);
      previewObjectUrlRef.current = null;
    }
  };

  useEffect(() => {
    return () => revokePreviewUrl();
  }, []);

  useEffect(() => {
    if (isAuthModalOpen && authStep === 'profile' && currentUser) {
      setName(currentUser.name || '');
      if (!avatarFile) {
        setAvatarDataUrl(
          currentUser.avatarUrl ||
            'https://images.unsplash.com/photo-1534528741775-53994a69daeb?w=120&auto=format&fit=crop&q=80'
        );
      }
    }
  }, [isAuthModalOpen, authStep, currentUser?.id, currentUser?.name, currentUser?.avatarUrl]);

  useEffect(() => {
    if (resendCooldown <= 0) return;
    const timer = setInterval(() => {
      setResendCooldown(prev => (prev > 0 ? prev - 1 : 0));
    }, 1000);
    return () => clearInterval(timer);
  }, [resendCooldown]);

  if (!isAuthModalOpen) return null;

  const switchAuthStep = (step: 'login' | 'register' | 'verify' | 'profile' | 'forgot_password' | 'reset_password' | 'identity_recovery') => {
    if (authStep === 'identity_recovery' && step !== 'identity_recovery' && !currentUser) {
      void supabaseAuthService.logout().catch(() => {});
    }
    setAuthFeedback(null);
    setAuthStep(step);
  };

  const handleCloseModal = () => {
    if (authStep === 'identity_recovery' && !currentUser) {
      void supabaseAuthService.logout().catch(() => {});
    }
    setIsAuthModalOpen(false);
  };

  const handleFileChange = (e: React.ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0];
    if (!file) return;

    const validation = validateImageFile(file);
    if (!validation.valid) {
      addToast('تنبيه الصورة', validation.error || 'ملف الصورة غير صالح.', 'warning');
      return;
    }

    revokePreviewUrl();
    setAvatarFile(file);
    const objectUrl = URL.createObjectURL(file);
    previewObjectUrlRef.current = objectUrl;
    setAvatarDataUrl(objectUrl);
  };

  const handleLoginSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!email || !password) return;
    setLoading(true);
    try {
      await loginUserWithEmail(email.trim(), password);
    } finally {
      setLoading(false);
    }
  };

  const handleIdentityRecoverySubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!recoveryKey.trim()) return;
    setLoading(true);
    try {
      await recoverIdentityUsingKey(recoveryKey.trim());
    } finally {
      setLoading(false);
    }
  };

  const handleRegisterSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!email || !password || !name) return;
    setLoading(true);
    setUploadProgress(25);
    try {
      const safeInitialAvatar = avatarDataUrl.startsWith('blob:') ? undefined : avatarDataUrl;
      setUploadProgress(60);
      const ok = await registerUserWithEmail(
        email.trim(),
        password,
        name.trim(),
        safeInitialAvatar,
        avatarFile
      );
      if (ok) {
        revokePreviewUrl();
        setAvatarFile(null);
      }
      setUploadProgress(100);
      await new Promise((r) => setTimeout(r, 200));
    } catch (err: any) {
      addToast('خطأ في التسجيل', err.message || 'فشل إنشاء حساب المطور', 'error');
    } finally {
      setLoading(false);
      setUploadProgress(0);
    }
  };

  const handleResetSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    const cleanEmail = email.trim();
    if (!cleanEmail) return;
    setLoading(true);
    setAuthFeedback(null);
    try {
      const ok = await sendPasswordReset(cleanEmail);
      if (ok === true) {
        switchAuthStep('login');
      }
    } finally {
      setLoading(false);
    }
  };

  const handleResendVerification = async () => {
    if (resendCooldown > 0 || resendLoading) return;
    const targetEmail = (pendingRegisterEmail || email).trim();
    if (!targetEmail) {
      setAuthFeedback({
        type: 'warning',
        message: 'يرجى إدخال البريد الإلكتروني لإعادة إرسال رسالة التفعيل.',
      });
      return;
    }
    setResendLoading(true);
    try {
      const ok = await resendVerificationEmail(targetEmail);
      if (ok) {
        setResendCooldown(30);
      }
    } finally {
      setResendLoading(false);
    }
  };

  const handleVerifyAndLogin = async () => {
    const targetEmail = (pendingRegisterEmail || email).trim();
    setLoading(true);
    try {
      await checkEmailConfirmed(targetEmail, password || undefined);
    } finally {
      setLoading(false);
    }
  };

  const handleUpdatePasswordSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!newPassword || newPassword.length < 6) {
      setAuthFeedback({
        type: 'warning',
        message: 'يجب أن تتكون كلمة المرور الجديدة من 6 أحرف على الأقل.',
      });
      return;
    }
    if (newPassword !== confirmNewPassword) {
      setAuthFeedback({
        type: 'warning',
        message: 'كلمتا المرور غير متطابقتين.',
      });
      return;
    }
    setLoading(true);
    try {
      const ok = await updatePassword(newPassword);
      if (ok) {
        setNewPassword('');
        setConfirmNewPassword('');
      }
    } finally {
      setLoading(false);
    }
  };

  const handleProfileSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setLoading(true);
    setUploadProgress(5);
    try {
      let finalAvatarUrl = avatarDataUrl;
      if (avatarFile) {
        const res = await compressAndUploadImage(
          avatarFile,
          currentUser?.id,
          (p) => setUploadProgress(Math.max(5, Math.min(75, Math.round(p * 0.75)))),
          'public_assets'
        );
        finalAvatarUrl = res.downloadUrl;
      } else if (finalAvatarUrl.startsWith('blob:')) {
        const res = await compressAndUploadImage(
          finalAvatarUrl,
          currentUser?.id,
          (p) => setUploadProgress(Math.max(5, Math.min(75, Math.round(p * 0.75)))),
          'public_assets'
        );
        finalAvatarUrl = res.downloadUrl;
      }
      setUploadProgress(85);
      await saveUserProfile(name.trim(), finalAvatarUrl);
      revokePreviewUrl();
      setAvatarFile(null);
      setUploadProgress(100);
      await new Promise((r) => setTimeout(r, 200));
    } catch (err: any) {
      addToast('خطأ في الملف الشخصي', err.message || 'تعذر تحديث البيانات', 'error');
    } finally {
      setLoading(false);
      setUploadProgress(0);
    }
  };

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center p-4 bg-slate-950/80 backdrop-blur-sm overflow-y-auto" dir="rtl">
      <div className="bg-slate-900 rounded-3xl max-w-md w-full p-6 border border-slate-800 shadow-2xl relative my-8 text-white">
        
        {/* Close Button */}
        <button
          onClick={handleCloseModal}
          className="absolute top-4 left-4 p-2 rounded-xl text-slate-400 hover:text-white hover:bg-slate-800 transition-colors"
        >
          <X className="w-5 h-5" />
        </button>

        {/* Modal Header */}
        <div className="text-center mb-6">
          <div className={`w-12 h-12 rounded-2xl flex items-center justify-center mx-auto mb-3 border ${
            authStep === 'verify'
              ? 'bg-emerald-500/10 text-emerald-400 border-emerald-500/20'
              : authStep === 'identity_recovery'
                ? 'bg-amber-500/10 text-amber-400 border-amber-500/20'
                : 'bg-indigo-500/10 text-indigo-400 border-indigo-500/20'
          }`}>
            {authStep === 'verify' ? <MailCheck className="w-6 h-6" /> : authStep === 'identity_recovery' ? <KeyRound className="w-6 h-6" /> : <ShieldCheck className="w-6 h-6" />}
          </div>
          <h3 className="text-lg font-black text-white">
            {authStep === 'login' && 'تسجيل الدخول إلى حسابك'}
            {authStep === 'register' && 'إنشاء حساب مطور حقيقي'}
            {authStep === 'verify' && 'تأكيد وتفعيل البريد الإلكتروني'}
            {authStep === 'forgot_password' && 'استعادة كلمة المرور'}
            {authStep === 'reset_password' && 'تعيين كلمة مرور جديدة'}
            {authStep === 'profile' && 'إعداد الملف الشخصي والصورة'}
            {authStep === 'identity_recovery' && 'استعادة وربط الهوية (Identity Recovery)'}
          </h3>
          <p className="text-xs text-slate-400 mt-1">
            {authStep === 'login' && 'أدخل بياناتك السحابية الموثقة للوصول إلى بطاقات الاختبار'}
            {authStep === 'register' && 'سجل حسابك الحقيقي للبدء في نشر بطاقات التطبيقات والتبادل'}
            {authStep === 'verify' && 'التحقق من البريد الإلكتروني إلزامي لتنشيط حسابك وضمان أمان المنصة'}
            {authStep === 'forgot_password' && 'أدخل بريدك الإلكتروني لتلقي رابط إعادة التعيين الآمن'}
            {authStep === 'reset_password' && 'أدخل كلمة المرور الجديدة لتأمين حسابك واستئناف الدخول'}
            {authStep === 'profile' && 'تعديل اسمك وصورتك الشخصية الظاهرة في بطاقاتك المنشورة'}
            {authStep === 'identity_recovery' && 'تم اكتشاف تعارض في معرّف الحساب. أدخل مفتاح الاسترداد الخاص بك لربط الحساب الأصلي بأمان.'}
          </p>
        </div>

        {/* Inline Auth Feedback Banner */}
        {authFeedback && authStep !== 'profile' && authStep !== 'verify' && (
          <div
            className={`mb-4 p-3 rounded-2xl border text-xs font-bold leading-relaxed flex items-start gap-2.5 ${
              authFeedback.type === 'success'
                ? 'bg-emerald-500/10 border-emerald-500/30 text-emerald-300'
                : authFeedback.type === 'warning'
                  ? 'bg-amber-500/10 border-amber-500/30 text-amber-300'
                  : authFeedback.type === 'error'
                    ? 'bg-rose-500/10 border-rose-500/30 text-rose-300'
                    : 'bg-indigo-500/10 border-indigo-500/30 text-indigo-300'
            }`}
          >
            <AlertTriangle className="w-4 h-4 shrink-0 mt-0.5" />
            <span>{authFeedback.message}</span>
          </div>
        )}

        {/* Google Fast Auth */}
        {(authStep === 'login' || authStep === 'register') && (
          <div className="space-y-4">
            <button
              onClick={async () => {
                if (loading) return;
                setLoading(true);
                try {
                  await loginWithGoogle();
                } finally {
                  setLoading(false);
                }
              }}
              disabled={loading}
              type="button"
              className="w-full py-3 px-4 rounded-2xl border border-slate-700 bg-slate-800 hover:bg-slate-750 transition-colors flex items-center justify-center gap-3 text-xs font-bold text-white shadow-xs disabled:opacity-50"
            >
              {loading ? (
                <Loader2 className="w-4 h-4 animate-spin shrink-0 text-indigo-400" />
              ) : (
                <svg className="w-4 h-4 shrink-0" viewBox="0 0 24 24">
                  <path fill="#4285F4" d="M22.56 12.25c0-.78-.07-1.53-.2-2.25H12v4.26h5.92c-.26 1.37-1.04 2.53-2.21 3.31v2.77h3.57c2.08-1.92 3.28-4.74 3.28-8.09z"/>
                  <path fill="#34A853" d="M12 23c2.97 0 5.46-.98 7.28-2.66l-3.57-2.77c-.98.66-2.23 1.06-3.71 1.06-2.86 0-5.29-1.93-6.16-4.53H2.18v2.84C3.99 20.53 7.7 23 12 23z"/>
                  <path fill="#FBBC05" d="M5.84 14.09c-.22-.66-.35-1.36-.35-2.09s.13-1.43.35-2.09V7.06H2.18C1.43 8.55 1 10.22 1 12s.43 3.45 1.18 4.94l2.85-2.22.81-.63z"/>
                  <path fill="#EA4335" d="M12 5.38c1.62 0 3.06.56 4.21 1.64l3.15-3.15C17.45 2.09 14.97 1 12 1 7.7 1 3.99 3.47 2.18 7.06l3.66 2.84c.87-2.6 3.3-4.52 6.16-4.52z"/>
                </svg>
              )}
              <span>{loading ? 'جاري تسجيل الدخول عبر Google...' : 'تسجيل الدخول الفوري بحساب Google الحقيقي'}</span>
            </button>

            <div className="relative my-4 text-center">
              <span className="bg-slate-900 px-3 text-[11px] font-bold text-slate-500 relative z-10">
                أو عبر البريد الإلكتروني
              </span>
              <div className="absolute inset-0 flex items-center">
                <div className="w-full border-t border-slate-800"></div>
              </div>
            </div>
          </div>
        )}

        {/* STEP: Login */}
        {authStep === 'login' && (
          <form onSubmit={handleLoginSubmit} className="space-y-3">
            <div>
              <label className="block text-xs font-bold text-slate-300 mb-1">
                البريد الإلكتروني <span className="text-rose-500">*</span>
              </label>
              <div className="relative">
                <Mail className="w-4 h-4 text-slate-400 absolute right-3.5 top-1/2 -translate-y-1/2" />
                <input
                  type="email"
                  required
                  value={email}
                  onChange={(e) => setEmail(e.target.value)}
                  placeholder="name@domain.com"
                  className="w-full pr-10 pl-3 py-2.5 rounded-2xl bg-slate-800 border border-slate-700 text-xs text-white outline-none focus:ring-2 focus:ring-indigo-500/20"
                />
              </div>
            </div>

            <div>
              <div className="flex items-center justify-between mb-1">
                <label className="text-xs font-bold text-slate-300">
                  كلمة المرور <span className="text-rose-500">*</span>
                </label>
                <button
                  type="button"
                  onClick={() => switchAuthStep('forgot_password')}
                  className="text-[11px] text-indigo-400 hover:underline"
                >
                  نسيت كلمة المرور؟
                </button>
              </div>
              <div className="relative">
                <Lock className="w-4 h-4 text-slate-400 absolute right-3.5 top-1/2 -translate-y-1/2" />
                <input
                  type="password"
                  required
                  value={password}
                  onChange={(e) => setPassword(e.target.value)}
                  placeholder="••••••••"
                  className="w-full pr-10 pl-3 py-2.5 rounded-2xl bg-slate-800 border border-slate-700 text-xs text-white outline-none focus:ring-2 focus:ring-indigo-500/20"
                />
              </div>
            </div>

            <button
              type="submit"
              disabled={loading}
              className="w-full py-3 rounded-2xl text-xs font-bold text-white bg-indigo-600 hover:bg-indigo-700 transition-colors shadow-sm mt-2 disabled:opacity-50"
            >
              {loading ? 'جاري التحقق...' : 'دخول لحسابي'}
            </button>

            <div className="text-center pt-2">
              <button
                type="button"
                onClick={() => switchAuthStep('register')}
                className="text-xs font-bold text-indigo-400 hover:underline"
              >
                ليس لديك حساب؟ أنشئ حساباً جديداً الآن
              </button>
            </div>
          </form>
        )}

        {/* STEP: Register */}
        {authStep === 'register' && (
          <form onSubmit={handleRegisterSubmit} className="space-y-3">
            <div>
              <label className="block text-xs font-bold text-slate-300 mb-1">
                الاسم الكامل <span className="text-rose-500">*</span>
              </label>
              <div className="relative">
                <User className="w-4 h-4 text-slate-400 absolute right-3.5 top-1/2 -translate-y-1/2" />
                <input
                  type="text"
                  required
                  value={name}
                  onChange={(e) => setName(e.target.value)}
                  placeholder="مثال: عبدالله السعدي"
                  className="w-full pr-10 pl-3 py-2.5 rounded-2xl bg-slate-800 border border-slate-700 text-xs text-white outline-none focus:ring-2 focus:ring-indigo-500/20"
                />
              </div>
            </div>

            <div>
              <label className="block text-xs font-bold text-slate-300 mb-1">
                البريد الإلكتروني <span className="text-rose-500">*</span>
              </label>
              <div className="relative">
                <Mail className="w-4 h-4 text-slate-400 absolute right-3.5 top-1/2 -translate-y-1/2" />
                <input
                  type="email"
                  required
                  value={email}
                  onChange={(e) => setEmail(e.target.value)}
                  placeholder="name@domain.com"
                  className="w-full pr-10 pl-3 py-2.5 rounded-2xl bg-slate-800 border border-slate-700 text-xs text-white outline-none focus:ring-2 focus:ring-indigo-500/20"
                />
              </div>
            </div>

            <div>
              <label className="block text-xs font-bold text-slate-300 mb-1">
                كلمة المرور (6 أحرف فأكثر) <span className="text-rose-500">*</span>
              </label>
              <div className="relative">
                <Lock className="w-4 h-4 text-slate-400 absolute right-3.5 top-1/2 -translate-y-1/2" />
                <input
                  type="password"
                  required
                  minLength={6}
                  value={password}
                  onChange={(e) => setPassword(e.target.value)}
                  placeholder="••••••••"
                  className="w-full pr-10 pl-3 py-2.5 rounded-2xl bg-slate-800 border border-slate-700 text-xs text-white outline-none focus:ring-2 focus:ring-indigo-500/20"
                />
              </div>
            </div>

            {loading && uploadProgress > 0 && (
              <div className="space-y-1">
                <div className="flex justify-between text-[11px] text-slate-400 font-bold">
                  <span>
                    {uploadProgress <= 75
                      ? 'جاري معالجة وحفظ الصورة الشخصية...'
                      : 'جاري حفظ بيانات الحساب...'}
                  </span>
                  <span>{uploadProgress}%</span>
                </div>
                <div className="w-full h-1.5 rounded-full bg-slate-800 overflow-hidden">
                  <div className="h-full bg-emerald-500 rounded-full transition-all duration-300" style={{ width: `${uploadProgress}%` }} />
                </div>
              </div>
            )}

            <button
              type="submit"
              disabled={loading}
              className="w-full py-3 rounded-2xl text-xs font-bold text-white bg-indigo-600 hover:bg-indigo-700 transition-colors shadow-sm mt-2 disabled:opacity-50"
            >
              {loading ? 'جاري التسجيل...' : 'تأكيد وإنشاء الحساب الحقيقي'}
            </button>

            <div className="text-center pt-2">
              <button
                type="button"
                onClick={() => switchAuthStep('login')}
                className="text-xs font-bold text-indigo-400 hover:underline"
              >
                لديك حساب بالفعل؟ سجل الدخول
              </button>
            </div>
          </form>
        )}

        {/* STEP: Mandatory Email Verification */}
        {authStep === 'verify' && (
          <div className="space-y-4">
            <div className={`p-4 rounded-2xl border text-xs leading-relaxed ${
              authFeedback?.type === 'warning'
                ? 'bg-amber-500/10 border-amber-500/30 text-amber-200'
                : authFeedback?.type === 'error'
                  ? 'bg-rose-500/10 border-rose-500/30 text-rose-200'
                  : 'bg-emerald-500/10 border-emerald-500/30 text-emerald-200'
            }`}>
              <p className="font-bold mb-2">
                {authFeedback?.message ||
                  'تم إنشاء الحساب بنجاح! لقد أرسلنا رسالة تحقق إلى بريدك الإلكتروني، يرجى فتح صندوق الوارد (أو مجلد الرسائل غير المرغوب فيها Spam) والضغط على رابط التفعيل لتنشيط حسابك والدخول.'}
              </p>
              {(pendingRegisterEmail || email) && (
                <div className="mt-2 px-3 py-2 rounded-xl bg-slate-900/70 border border-slate-700/80 text-slate-200 font-mono text-[11px] flex items-center justify-between gap-2" dir="ltr">
                  <span className="truncate">{pendingRegisterEmail || email}</span>
                  <Mail className="w-3.5 h-3.5 text-emerald-400 shrink-0" />
                </div>
              )}
            </div>

            {(!pendingRegisterEmail) && (
              <div>
                <label className="block text-xs font-bold text-slate-300 mb-1">
                  البريد الإلكتروني <span className="text-rose-500">*</span>
                </label>
                <div className="relative">
                  <Mail className="w-4 h-4 text-slate-400 absolute right-3.5 top-1/2 -translate-y-1/2" />
                  <input
                    type="email"
                    required
                    value={email}
                    onChange={(e) => setEmail(e.target.value)}
                    placeholder="name@domain.com"
                    className="w-full pr-10 pl-3 py-2.5 rounded-2xl bg-slate-800 border border-slate-700 text-xs text-white outline-none focus:ring-2 focus:ring-indigo-500/20"
                  />
                </div>
              </div>
            )}

            <div className="space-y-2.5">
              <button
                type="button"
                onClick={handleVerifyAndLogin}
                disabled={loading}
                className="w-full py-3 rounded-2xl text-xs font-bold text-white bg-emerald-600 hover:bg-emerald-700 transition-colors shadow-sm flex items-center justify-center gap-2 disabled:opacity-50"
              >
                {loading ? (
                  <>
                    <Loader2 className="w-4 h-4 animate-spin" />
                    <span>جاري التحقق من التفعيل...</span>
                  </>
                ) : (
                  <>
                    <CheckCircle2 className="w-4 h-4" />
                    <span>تحققت من البريد (تسجيل الدخول)</span>
                  </>
                )}
              </button>

              <button
                type="button"
                onClick={handleResendVerification}
                disabled={resendLoading || resendCooldown > 0}
                className="w-full py-2.5 rounded-2xl text-xs font-bold text-indigo-300 bg-slate-800 hover:bg-slate-750 border border-slate-700 transition-colors flex items-center justify-center gap-2 disabled:opacity-50"
              >
                {resendLoading ? (
                  <>
                    <Loader2 className="w-4 h-4 animate-spin" />
                    <span>جاري إعادة الإرسال...</span>
                  </>
                ) : resendCooldown > 0 ? (
                  <span>يمكنك إعادة الإرسال بعد {resendCooldown} ثانية</span>
                ) : (
                  <>
                    <RefreshCw className="w-4 h-4" />
                    <span>إعادة إرسال رسالة التحقق</span>
                  </>
                )}
              </button>
            </div>

            <div className="text-center pt-1">
              <button
                type="button"
                onClick={() => switchAuthStep('login')}
                className="text-xs font-bold text-indigo-400 hover:underline"
              >
                العودة إلى تسجيل الدخول بحساب آخر
              </button>
            </div>
          </div>
        )}

        {/* STEP: Forgot Password */}
        {authStep === 'forgot_password' && (
          <form onSubmit={handleResetSubmit} className="space-y-4">
            <div>
              <label className="block text-xs font-bold text-slate-300 mb-1">
                البريد الإلكتروني المسجل <span className="text-rose-500">*</span>
              </label>
              <div className="relative">
                <Mail className="w-4 h-4 text-slate-400 absolute right-3.5 top-1/2 -translate-y-1/2" />
                <input
                  type="email"
                  required
                  value={email}
                  onChange={(e) => setEmail(e.target.value)}
                  placeholder="name@domain.com"
                  className="w-full pr-10 pl-3 py-2.5 rounded-2xl bg-slate-800 border border-slate-700 text-xs text-white outline-none focus:ring-2 focus:ring-indigo-500/20"
                />
              </div>
            </div>

            <button
              type="submit"
              disabled={loading}
              className="w-full py-3 rounded-2xl text-xs font-bold text-white bg-indigo-600 hover:bg-indigo-700 transition-colors shadow-sm flex items-center justify-center gap-1.5 disabled:opacity-50"
            >
              <KeyRound className="w-4 h-4" />
              <span>{loading ? 'جاري الإرسال...' : 'إرسال رابط استعادة كلمة المرور'}</span>
            </button>

            <div className="text-center">
              <button
                type="button"
                onClick={() => switchAuthStep('login')}
                className="text-xs font-bold text-indigo-400 hover:underline"
              >
                العودة إلى تسجيل الدخول
              </button>
            </div>
          </form>
        )}

        {/* STEP: Reset Password (after clicking Supabase recovery email link) */}
        {authStep === 'reset_password' && (
          <form onSubmit={handleUpdatePasswordSubmit} className="space-y-4">
            <div>
              <label className="block text-xs font-bold text-slate-300 mb-1">
                كلمة المرور الجديدة (6 أحرف فأكثر) <span className="text-rose-500">*</span>
              </label>
              <div className="relative">
                <Lock className="w-4 h-4 text-slate-400 absolute right-3.5 top-1/2 -translate-y-1/2" />
                <input
                  type="password"
                  required
                  minLength={6}
                  value={newPassword}
                  onChange={(e) => setNewPassword(e.target.value)}
                  placeholder="••••••••"
                  className="w-full pr-10 pl-3 py-2.5 rounded-2xl bg-slate-800 border border-slate-700 text-xs text-white outline-none focus:ring-2 focus:ring-indigo-500/20"
                />
              </div>
            </div>

            <div>
              <label className="block text-xs font-bold text-slate-300 mb-1">
                تأكيد كلمة المرور الجديدة <span className="text-rose-500">*</span>
              </label>
              <div className="relative">
                <Lock className="w-4 h-4 text-slate-400 absolute right-3.5 top-1/2 -translate-y-1/2" />
                <input
                  type="password"
                  required
                  minLength={6}
                  value={confirmNewPassword}
                  onChange={(e) => setConfirmNewPassword(e.target.value)}
                  placeholder="••••••••"
                  className="w-full pr-10 pl-3 py-2.5 rounded-2xl bg-slate-800 border border-slate-700 text-xs text-white outline-none focus:ring-2 focus:ring-indigo-500/20"
                />
              </div>
            </div>

            <button
              type="submit"
              disabled={loading}
              className="w-full py-3 rounded-2xl text-xs font-bold text-white bg-emerald-600 hover:bg-emerald-700 transition-colors shadow-sm flex items-center justify-center gap-1.5 disabled:opacity-50"
            >
              <KeyRound className="w-4 h-4" />
              <span>{loading ? 'جاري التحديث...' : 'حفظ كلمة المرور الجديدة'}</span>
            </button>

            <div className="text-center">
              <button
                type="button"
                onClick={() => switchAuthStep('login')}
                className="text-xs font-bold text-indigo-400 hover:underline"
              >
                العودة إلى تسجيل الدخول
              </button>
            </div>
          </form>
        )}

        {/* STEP: Profile Setup */}
        {authStep === 'profile' && (
          <form onSubmit={handleProfileSubmit} className="space-y-4">
            <div className="text-center">
              <label className="block text-xs font-bold text-slate-300 mb-2">
                صورة الحساب الشخصية (ارفع من الجهاز) <span className="text-rose-500">*</span>
              </label>
              <div className="relative inline-block group">
                <AppImage 
                  src={avatarDataUrl} 
                  alt="Avatar Preview" 
                  fallbackType="avatar"
                  containerClassName="rounded-3xl mx-auto"
                  className="w-24 h-24 rounded-3xl object-cover ring-4 ring-indigo-500/30 shadow-md" 
                />
                <label className="absolute inset-0 bg-slate-950/60 rounded-3xl opacity-0 group-hover:opacity-100 transition-opacity flex items-center justify-center cursor-pointer text-white">
                  <Camera className="w-6 h-6" />
                  <input 
                    type="file" 
                    accept="image/jpeg,image/png,image/webp" 
                    onChange={handleFileChange} 
                    className="hidden" 
                  />
                </label>
              </div>
              <p className="text-[10px] text-slate-400 mt-2">
                انقر على الصورة لاختيار ملف صورة من جهازك
              </p>
            </div>

            <div>
              <label className="block text-xs font-bold text-slate-300 mb-1">
                اسمك الكامل <span className="text-rose-500">*</span>
              </label>
              <div className="relative">
                <User className="w-4 h-4 text-slate-400 absolute right-3.5 top-1/2 -translate-y-1/2" />
                <input
                  type="text"
                  required
                  value={name}
                  onChange={(e) => setName(e.target.value)}
                  placeholder="مثال: عبدالله السعدي"
                  className="w-full pr-10 pl-3 py-2.5 rounded-2xl bg-slate-800 border border-slate-700 text-xs text-white outline-none focus:ring-2 focus:ring-indigo-500/20"
                />
              </div>
            </div>

            {loading && uploadProgress > 0 && (
              <div className="space-y-1">
                <div className="flex justify-between text-[11px] text-slate-400 font-bold">
                  <span>
                    {uploadProgress <= 75
                      ? 'جاري معالجة وحفظ الصورة الشخصية...'
                      : 'جاري حفظ بيانات الحساب...'}
                  </span>
                  <span>{uploadProgress}%</span>
                </div>
                <div className="w-full h-1.5 rounded-full bg-slate-800 overflow-hidden">
                  <div className="h-full bg-emerald-500 rounded-full transition-all duration-300" style={{ width: `${uploadProgress}%` }} />
                </div>
              </div>
            )}

            <button
              type="submit"
              disabled={loading}
              className="w-full py-3 rounded-2xl text-xs font-bold text-white bg-emerald-600 hover:bg-emerald-700 transition-colors shadow-sm flex items-center justify-center gap-1.5 disabled:opacity-50"
            >
              {loading ? (
                <>
                  <Loader2 className="w-4 h-4 animate-spin" />
                  <span>جاري حفظ البيانات...</span>
                </>
              ) : (
                <>
                  <Sparkles className="w-4 h-4" />
                  <span>حفظ البيانات في السحابة</span>
                </>
              )}
            </button>
          </form>
        )}

        {/* STEP: Identity Recovery */}
        {authStep === 'identity_recovery' && (
          <form onSubmit={handleIdentityRecoverySubmit} className="space-y-4">
            <div className="p-4 rounded-2xl bg-amber-500/10 border border-amber-500/30 text-amber-200 text-xs leading-relaxed">
              <p className="font-bold mb-1">تعارض في معرّف الهوية (IDENTITY_EMAIL_CONFLICT)</p>
              <p>حسابك مسجل في قاعدة البيانات بمعرّف مختلف عن معرّف الجلسة الحالي. أدخل مفتاح الاسترداد المخصص لحسابك لإتمام عملية الربط الآمن.</p>
            </div>

            <div>
              <label className="block text-xs font-bold text-slate-300 mb-1">
                مفتاح الاسترداد (Recovery Key) <span className="text-rose-500">*</span>
              </label>
              <div className="relative">
                <KeyRound className="w-4 h-4 text-slate-400 absolute right-3.5 top-1/2 -translate-y-1/2" />
                <input
                  type="text"
                  required
                  value={recoveryKey}
                  onChange={(e) => setRecoveryKey(e.target.value)}
                  placeholder="testhub_rec_..."
                  className="w-full pr-10 pl-3 py-2.5 rounded-2xl bg-slate-800 border border-slate-700 text-xs text-white font-mono outline-none focus:ring-2 focus:ring-indigo-500/20"
                />
              </div>
            </div>

            <button
              type="submit"
              disabled={loading}
              className="w-full py-3 rounded-2xl text-xs font-bold text-white bg-indigo-600 hover:bg-indigo-700 transition-colors shadow-sm flex items-center justify-center gap-2 disabled:opacity-50"
            >
              {loading ? (
                <>
                  <Loader2 className="w-4 h-4 animate-spin" />
                  <span>جاري استعادة وربط الهوية...</span>
                </>
              ) : (
                <>
                  <ShieldCheck className="w-4 h-4" />
                  <span>تأكيد مفتاح الاسترداد وربط الحساب</span>
                </>
              )}
            </button>

            <div className="text-center pt-2">
              <button
                type="button"
                onClick={() => switchAuthStep('login')}
                className="text-xs font-bold text-indigo-400 hover:underline"
              >
                العودة إلى تسجيل الدخول
              </button>
            </div>
          </form>
        )}

      </div>
    </div>
  );
};