export interface BandwidthSample {
  rxAvgBps: number;
  rxPeakBps: number;
  txAvgBps: number;
}

interface BandwidthSummary {
  avg: number;
  peak: number;
}

export const BANDWIDTH_BUCKET_SECONDS: number = 5;
export const BANDWIDTH_HISTORY_MAX_POINTS: number = 120; // 120 * 5s = 10 minutes

function formatRateCompact(bytesPerSec: number): string {
  if (bytesPerSec < 1024) {
    return `${Math.round(bytesPerSec)} B/s`;
  }
  if (bytesPerSec < 1024 * 1024) {
    return `${(bytesPerSec / 1024).toFixed(bytesPerSec >= 100 * 1024 ? 0 : 1)} KB/s`;
  }
  return `${(bytesPerSec / (1024 * 1024)).toFixed(2)} MB/s`;
}

function niceScaleMax(rawMax: number): number {
  const floor = 100 * 1024; // 100 KB/s minimum scale
  const target = Math.max(floor, rawMax * 1.15);
  const steps: number[] = [
    100 * 1024,
    200 * 1024,
    500 * 1024,
    1024 * 1024,
    2 * 1024 * 1024,
    4 * 1024 * 1024,
    6 * 1024 * 1024,
    10 * 1024 * 1024
  ];
  for (let i = 0; i < steps.length; i++) {
    if (target <= steps[i]) {
      return steps[i];
    }
  }
  return Math.ceil(target / (1024 * 1024)) * 1024 * 1024;
}

@Component
export struct BandwidthChart {
  @Prop @Watch('onDataChange') samples: BandwidthSample[] = [];
  @Prop @Watch('onDataChange') historyVersion: number = 0;

  private settings: RenderingContextSettings = new RenderingContextSettings(true);
  private ctx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);
  private canvasReady: boolean = false;
  private canvasW: number = 0;
  private canvasH: number = 0;

  private onDataChange(): void {
    if (this.canvasReady) {
      this.drawChart();
    }
  }

  private computeSummary(): BandwidthSummary {
    if (this.samples.length === 0) {
      return { avg: 0, peak: 0 };
    }
    let sum = 0;
    let peak = 0;
    for (let i = 0; i < this.samples.length; i++) {
      const s = this.samples[i];
      sum += s.rxAvgBps;
      if (s.rxPeakBps > peak) {
        peak = s.rxPeakBps;
      }
      if (s.rxAvgBps > peak) {
        peak = s.rxAvgBps;
      }
    }
    return { avg: sum / this.samples.length, peak };
  }

  private drawChart(): void {
    const w = this.canvasW > 0 ? this.canvasW : this.ctx.width;
    const h = this.canvasH > 0 ? this.canvasH : this.ctx.height;
    if (w <= 0 || h <= 0) {
      return;
    }

    const ctx = this.ctx;
    ctx.clearRect(0, 0, w, h);

    const padTop = 8;
    const padBottom = 6;
    const padLeft = 4;
    const padRight = 4;
    const plotW = Math.max(1, w - padLeft - padRight);
    const plotH = Math.max(1, h - padTop - padBottom);

    let maxData = 0;
    for (let i = 0; i < this.samples.length; i++) {
      const s = this.samples[i];
      if (s.rxPeakBps > maxData) {
        maxData = s.rxPeakBps;
      }
      if (s.rxAvgBps > maxData) {
        maxData = s.rxAvgBps;
      }
      if (s.txAvgBps > maxData) {
        maxData = s.txAvgBps;
      }
    }
    const yMax = niceScaleMax(maxData);

    // Subtle horizontal grid lines (top, mid, bottom)
    ctx.strokeStyle = '#1E293B';
    ctx.lineWidth = 1;
    const gridLevels: number[] = [0, 0.5, 1];
    for (let i = 0; i < gridLevels.length; i++) {
      const y = padTop + plotH * gridLevels[i];
      ctx.beginPath();
      ctx.moveTo(padLeft, y);
      ctx.lineTo(w - padRight, y);
      ctx.stroke();
    }

    const n = this.samples.length;
    if (n > 0) {
      const slots = BANDWIDTH_HISTORY_MAX_POINTS;
      const stepX = plotW / Math.max(1, slots - 1);
      const startSlot = slots - n;
      const baseY = padTop + plotH;

      // 5s peak spikes (translucent sky bars) so brief bursts stay visible
      ctx.strokeStyle = 'rgba(56, 189, 248, 0.28)';
      ctx.lineWidth = Math.max(1, Math.min(2.5, stepX * 0.6));
      for (let i = 0; i < n; i++) {
        const s = this.samples[i];
        if (s.rxPeakBps <= s.rxAvgBps * 1.05) {
          continue;
        }
        const x = padLeft + (startSlot + i) * stepX;
        const yAvg = baseY - Math.min(1, s.rxAvgBps / yMax) * plotH;
        const yPeak = baseY - Math.min(1, s.rxPeakBps / yMax) * plotH;
        ctx.beginPath();
        ctx.moveTo(x, yAvg);
        ctx.lineTo(x, yPeak);
        ctx.stroke();
      }

      // Downlink average area fill
      ctx.beginPath();
      for (let i = 0; i < n; i++) {
        const x = padLeft + (startSlot + i) * stepX;
        const y = baseY - Math.min(1, this.samples[i].rxAvgBps / yMax) * plotH;
        if (i === 0) {
          ctx.moveTo(x, baseY);
          ctx.lineTo(x, y);
        } else {
          ctx.lineTo(x, y);
        }
      }
      const lastX = padLeft + (startSlot + n - 1) * stepX;
      ctx.lineTo(lastX, baseY);
      ctx.closePath();
      ctx.fillStyle = 'rgba(56, 189, 248, 0.16)';
      ctx.fill();

      // Downlink average line
      ctx.beginPath();
      for (let i = 0; i < n; i++) {
        const x = padLeft + (startSlot + i) * stepX;
        const y = baseY - Math.min(1, this.samples[i].rxAvgBps / yMax) * plotH;
        if (i === 0) {
          ctx.moveTo(x, y);
        } else {
          ctx.lineTo(x, y);
        }
      }
      ctx.strokeStyle = '#38BDF8';
      ctx.lineWidth = 1.5;
      ctx.stroke();

      // Uplink average line (green, mainly visible when mic is active)
      let hasTx = false;
      for (let i = 0; i < n; i++) {
        if (this.samples[i].txAvgBps > 512) {
          hasTx = true;
          break;
        }
      }
      if (hasTx) {
        ctx.beginPath();
        for (let i = 0; i < n; i++) {
          const x = padLeft + (startSlot + i) * stepX;
          const y = baseY - Math.min(1, this.samples[i].txAvgBps / yMax) * plotH;
          if (i === 0) {
            ctx.moveTo(x, y);
          } else {
            ctx.lineTo(x, y);
          }
        }
        ctx.strokeStyle = '#4ADE80';
        ctx.lineWidth = 1.2;
        ctx.stroke();
      }
    }

    // Y-axis scale labels
    ctx.font = '10vp sans-serif';
    ctx.fillStyle = '#64748B';
    ctx.fillText(formatRateCompact(yMax), padLeft + 2, padTop + 9);
    ctx.fillText(formatRateCompact(yMax / 2), padLeft + 2, padTop + plotH * 0.5 + 9);
  }

  build() {
    Column({ space: 4 }) {
      Row() {
        Text('10分钟带宽曲线 (5s/点)')
          .fontSize(11)
          .fontColor('#94A3B8')
        Blank()
        Text(`均值 ${formatRateCompact(this.computeSummary().avg)} · 峰值 ${formatRateCompact(this.computeSummary().peak)}`)
          .fontSize(10)
          .fontColor('#CBD5E1')
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Canvas(this.ctx)
        .width('100%')
        .height(86)
        .backgroundColor('#0B1120')
        .border({ width: 1, color: '#1E293B' })
        .borderRadius(8)
        .onReady(() => {
          this.canvasReady = true;
          this.drawChart();
        })
        .onAreaChange((_oldVal: Area, area: Area) => {
          this.canvasW = Number(area.width);
          this.canvasH = Number(area.height);
          if (this.canvasReady) {
            this.drawChart();
          }
        })

      Row() {
        Text('-10m')
          .fontSize(9)
          .fontColor('#64748B')
        Blank()
        Text('-5m')
          .fontSize(9)
          .fontColor('#64748B')
        Blank()
        Row({ space: 6 }) {
          Text('● 下行')
            .fontSize(9)
            .fontColor('#38BDF8')
          Text('● 上行')
            .fontSize(9)
            .fontColor('#4ADE80')
          Text('现在')
            .fontSize(9)
            .fontColor('#64748B')
        }
      }
      .width('100%')
    }
    .width('100%')
  }
}
