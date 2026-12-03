import { ADMIN_API_ORIGIN } from "@/lib/api";

/**
 * Onboarding card for Android Bus Attendant app distribution.
 * Serves the built APK from Backend/Admin_Backend routes/appDownload.js — override with
 * VITE_ATTENDANT_PLAY_STORE_URL once a real Play Store listing exists.
 *
 * Uses ADMIN_API_ORIGIN (same base every other admin API call uses) rather than
 * window.location.origin: on the Pi, Admin_Frontend and Admin_Backend sit behind one reverse
 * proxy so the two happen to share an origin, but on Vercel+Render they're genuinely different
 * origins with no rewrite — window.location.origin there resolved to the Vercel domain, which
 * has no /api/download route at all, so the link 404'd.
 */
export function AppDownloadCard() {
  const playUrl =
    (import.meta.env.VITE_ATTENDANT_PLAY_STORE_URL as string | undefined)?.trim() ||
    `${ADMIN_API_ORIGIN}/api/download/attendant-app`;
  const qrSrc = `https://api.qrserver.com/v1/create-qr-code/?size=300x300&margin=0&data=${encodeURIComponent(playUrl)}`;

  return (
    <section className="landing-app-card" aria-labelledby="landing-app-card-title">
      <div className="landing-app-card__inner">
        <div className="landing-app-card__left">
          <span className="landing-app-card__small">For Staff &amp; Attendants</span>
          <h2 className="landing-app-card__title" id="landing-app-card-title">
            Download the Attendant App
          </h2>
          <p className="landing-app-card__desc">
            Manage ticketing, issue receipts via SMS, and trigger SOS alerts directly from your Android device.
          </p>
          <a
            href={playUrl}
            className="landing-app-card__btn landing-app-card__btn--play"
            target="_blank"
            rel="noopener noreferrer"
          >
            Download Bus Attendant&apos;s App
          </a>
          <p className="landing-app-card__about-title">About the App</p>
          <p className="landing-app-card__about-copy">
            The Bukidnon Bus Attendant App is the central tool for on-road operations. It synchronizes live
            passenger activity with the admin dashboard, keeps every receipt digital and traceable, and provides a
            direct safety line to control room responders through integrated SOS workflows.
          </p>
        </div>

        <div className="landing-app-card__right" aria-label="Scan to download">
          <h3 className="landing-app-card__qr-title">Scan to Install</h3>
          <p className="landing-app-card__qr-copy">Attendants can scan this during briefing to open the Android download.</p>
          <a href={playUrl} target="_blank" rel="noopener noreferrer" className="landing-app-card__qr-link">
            <img className="landing-app-card__qr" src={qrSrc} alt="QR code for Bus Attendant app download" loading="lazy" />
          </a>
        </div>
      </div>
    </section>
  );
}
