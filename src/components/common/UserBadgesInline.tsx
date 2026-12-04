import React from 'react';
import {
  BadgeCheck,
  Sparkles,
  Trophy,
  Heart,
  Shield,
  Crown,
  Award,
} from 'lucide-react';
import {
  StaffRole,
  USER_BADGE_DEFINITIONS,
  UserBadgeDefinition,
} from '../../types';

interface UserBadgesInlineProps {
  isVerifiedBadge?: boolean;
  staffRole?: StaffRole;
  userBadges?: string[];
  compact?: boolean;
  showBadges?: boolean;
  className?: string;
}

const BADGE_DEF_MAP = new Map<string, UserBadgeDefinition>(
  USER_BADGE_DEFINITIONS.map((def) => [def.key, def])
);

function renderBadgeIcon(iconName: UserBadgeDefinition['iconName'] | 'default') {
  switch (iconName) {
    case 'sparkles':
      return <Sparkles className="w-2.5 h-2.5 shrink-0" />;
    case 'trophy':
      return <Trophy className="w-2.5 h-2.5 shrink-0" />;
    case 'heart':
      return <Heart className="w-2.5 h-2.5 shrink-0" />;
    case 'shield':
      return <Shield className="w-2.5 h-2.5 shrink-0" />;
    case 'crown':
      return <Crown className="w-2.5 h-2.5 shrink-0" />;
    default:
      return <Award className="w-2.5 h-2.5 shrink-0" />;
  }
}

export const UserBadgesInline: React.FC<UserBadgesInlineProps> = ({
  isVerifiedBadge,
  staffRole,
  userBadges,
  compact = false,
  showBadges = true,
  className = '',
}) => {
  const hasVerified = Boolean(isVerifiedBadge);
  const roleLabel =
    staffRole === 'moderator' ? 'مشرف' : staffRole === 'supervisor' ? 'مراقب' : null;
  const normalizedBadges = showBadges && Array.isArray(userBadges)
    ? Array.from(new Set(userBadges.map((b) => String(b || '').trim()).filter(Boolean)))
    : [];

  if (!hasVerified && !roleLabel && normalizedBadges.length === 0) {
    return null;
  }

  return (
    <span className={`inline-flex items-center gap-1 flex-wrap align-middle ${className}`}>
      {hasVerified && (
        <span
          title="حساب موثّق"
          aria-label="حساب موثّق"
          className="inline-flex items-center justify-center shrink-0"
        >
          <BadgeCheck
            className={`${
              compact ? 'w-3.5 h-3.5' : 'w-4 h-4'
            } text-sky-400 fill-sky-500/20`}
          />
        </span>
      )}

      {roleLabel && (
        <span
          className={`inline-flex items-center gap-1 rounded-full border font-black shrink-0 ${
            compact ? 'px-1.5 py-0.5 text-[9px]' : 'px-2 py-0.5 text-[10px]'
          } ${
            staffRole === 'moderator'
              ? 'bg-violet-500/15 text-violet-300 border-violet-500/35'
              : 'bg-teal-500/15 text-teal-300 border-teal-500/35'
          }`}
        >
          <Shield className="w-2.5 h-2.5 shrink-0" />
          <span>{roleLabel}</span>
        </span>
      )}

      {normalizedBadges.map((key) => {
        const def = BADGE_DEF_MAP.get(key);
        const label = def ? def.label : key;
        const colorClass = def
          ? def.colorClass
          : 'bg-slate-700/60 text-slate-200 border-slate-600/60';
        const iconName = def ? def.iconName : 'default';

        return (
          <span
            key={key}
            title={label}
            className={`inline-flex items-center gap-1 rounded-full border font-bold shrink-0 ${
              compact ? 'px-1.5 py-0.5 text-[9px]' : 'px-2 py-0.5 text-[10px]'
            } ${colorClass}`}
          >
            {renderBadgeIcon(iconName)}
            <span>{label}</span>
          </span>
        );
      })}
    </span>
  );
};
