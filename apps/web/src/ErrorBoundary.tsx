import { Component, ErrorInfo, ReactNode } from "react";
import { IconBadge } from "./ui";
import { t } from "./i18n";

/**
 * Keeps a render failure from leaving a blank page. Records live in
 * IndexedDB, so a reload recovers them; the fallback says so instead of
 * looking like data was lost.
 */
export class ErrorBoundary extends Component<{ children: ReactNode }, { failed: boolean }> {
  state = { failed: false };

  static getDerivedStateFromError(): { failed: boolean } {
    return { failed: true };
  }

  componentDidCatch(error: Error, info: ErrorInfo) {
    console.error(JSON.stringify({
      event: "render_error",
      message: error.message,
      stack: error.stack,
      componentStack: info.componentStack,
    }));
  }

  render() {
    if (!this.state.failed) return this.props.children;
    return <main className="crash-screen">
      <div className="empty-timeline" role="alert">
        <IconBadge name="errorOutline" tone="amber" size={56} iconSize={28}/>
        <strong>{t("画面を表示できませんでした")}</strong>
        <p>{t("このブラウザの記録は残っています。再読み込みしてもう一度お試しください。")}</p>
        <button type="button" className="filled-button" onClick={() => window.location.reload()}>{t("再読み込み")}</button>
      </div>
    </main>;
  }
}
