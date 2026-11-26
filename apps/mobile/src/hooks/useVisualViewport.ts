import { useEffect, useState } from "react";

/**
 * Tracks mobile soft keyboard height using `window.visualViewport` so compose
 * toolbars and action bars stay docked cleanly above the keyboard on both iOS
 * WKWebView and Android System WebView.
 *
 * Ignores sub-100px WebKit viewport/safe-area jitter on iOS 16 when no keyboard
 * is open, and resets outer document scroll position after keyboard dismissal.
 */
export function useVisualViewportKeyboardOffset(): number {
  const [offset, setOffset] = useState(0);

  useEffect(() => {
    const vv = window.visualViewport;
    if (!vv) return;

    const update = () => {
      const rawDiff = Math.round(window.innerHeight - vv.height - vv.offsetTop);
      const keyboardHeight = rawDiff >= 100 ? rawDiff : 0;
      setOffset(keyboardHeight);
      document.documentElement.style.setProperty("--kb-offset", `${keyboardHeight}px`);
      if (keyboardHeight === 0 && (window.scrollY !== 0 || window.scrollX !== 0)) {
        window.scrollTo(0, 0);
      }
    };

    const handleFocusOut = () => {
      window.setTimeout(() => {
        if (window.scrollY !== 0 || window.scrollX !== 0) {
          window.scrollTo(0, 0);
        }
      }, 60);
    };

    update();
    vv.addEventListener("resize", update);
    vv.addEventListener("scroll", update);
    window.addEventListener("focusout", handleFocusOut);
    return () => {
      vv.removeEventListener("resize", update);
      vv.removeEventListener("scroll", update);
      window.removeEventListener("focusout", handleFocusOut);
      document.documentElement.style.setProperty("--kb-offset", "0px");
    };
  }, []);

  return offset;
}
