// Scans a QR code with the camera where the browser has BarcodeDetector.
import { useEffect, useRef, useState } from "react";

type Detector = { detect(v: HTMLVideoElement): Promise<{ rawValue: string }[]> };

export const canScan = typeof window !== "undefined" && "BarcodeDetector" in window;

export function Scanner({ onCode, label }: { onCode: (text: string) => void; label: string }) {
  const video = useRef<HTMLVideoElement>(null);
  const [error, setError] = useState("");
  useEffect(() => {
    let stream: MediaStream | null = null;
    let timer: ReturnType<typeof setInterval> | undefined;
    let gone = false;
    (async () => {
      try {
        stream = await navigator.mediaDevices.getUserMedia({ video: { facingMode: "environment" } });
        if (gone) return stream.getTracks().forEach((t) => t.stop());
        if (video.current) video.current.srcObject = stream;
        const D = (window as unknown as { BarcodeDetector: new (o: { formats: string[] }) => Detector }).BarcodeDetector;
        const det = new D({ formats: ["qr_code"] });
        timer = setInterval(async () => {
          if (!video.current || video.current.readyState < 2) return;
          const codes = await det.detect(video.current).catch(() => []);
          if (codes[0]?.rawValue) {
            clearInterval(timer);
            onCode(codes[0].rawValue);
          }
        }, 300);
      } catch {
        setError("The camera could not start. Paste the link instead.");
      }
    })();
    return () => {
      gone = true;
      clearInterval(timer);
      stream?.getTracks().forEach((t) => t.stop());
    };
  }, []);
  return error ? (
    <p className="error-text" role="alert">
      {error}
    </p>
  ) : (
    <video ref={video} className="preview-video" style={{ transform: "none" }} autoPlay playsInline muted aria-label={label} />
  );
}
