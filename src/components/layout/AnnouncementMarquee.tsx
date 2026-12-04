import React from 'react';
import type { AnnouncementMarqueeSettings } from '../../types';
import { normalizeAnnouncementMarqueeSettings } from '../../services/supabaseDataService';

interface AnnouncementMarqueeProps {
  settings: AnnouncementMarqueeSettings;
  isPreview?: boolean;
  className?: string;
}

export const AnnouncementMarquee: React.FC<AnnouncementMarqueeProps> = ({
  settings,
  isPreview = false,
  className = '',
}) => {
  const normalized = normalizeAnnouncementMarqueeSettings(settings);
  const trimmedText = normalized.text.trim();

  if (!isPreview && (!normalized.isEnabled || trimmedText.length === 0)) {
    return null;
  }

  const displayText =
    trimmedText.length > 0
      ? normalized.text
      : 'معاينة شريط الإعلانات — اكتب نص الإعلان هنا لمشاهدة الحركة المستمرة من اليسار إلى اليمين';

  const containerStyle: React.CSSProperties = {
    backgroundColor: normalized.backgroundColor,
    color: normalized.textColor,
    borderColor: normalized.borderWidth > 0 ? normalized.borderColor : 'transparent',
    borderStyle: normalized.borderWidth > 0 ? 'solid' : 'none',
    borderWidth: `${normalized.borderWidth}px`,
  };

  const viewportStyle = {
    '--marquee-duration': `${normalized.durationSeconds}s`,
  } as React.CSSProperties;

  return (
    <div
      role="region"
      aria-label="شريط الإعلانات"
      style={containerStyle}
      className={`w-full max-w-full overflow-hidden rounded-xl py-1.5 sm:py-2 px-2.5 shadow-sm transition-colors duration-150 ${className}`}
    >
      <div className="testhub-marquee-viewport" style={viewportStyle}>
        <div className="testhub-marquee-stage">
          <div className="testhub-marquee-item">
            <span
              dir="auto"
              className={`inline-block px-2 text-xs sm:text-sm font-bold leading-relaxed tracking-wide select-none ${
                trimmedText.length === 0 ? 'opacity-75' : ''
              }`}
            >
              {displayText}
            </span>
          </div>
        </div>
      </div>
    </div>
  );
};
