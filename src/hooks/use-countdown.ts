import { useEffect, useState } from 'react';

/** Seconds left until `at` (an ISO time), ticking each second; 0 once it's passed or when `at` is null. */
export function useCountdown(at: string | null | undefined) {
  const left = () => (at ? Math.max(0, Math.ceil((new Date(at).getTime() - Date.now()) / 1000)) : 0);
  const [secs, setSecs] = useState(left);
  useEffect(() => {
    setSecs(left());
    if (!at) return;
    const t = setInterval(() => {
      const s = left();
      setSecs(s);
      if (s <= 0) clearInterval(t);
    }, 1000);
    return () => clearInterval(t);
  }, [at]); // eslint-disable-line react-hooks/exhaustive-deps
  return secs;
}

export const mmss = (s: number) => `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`;
