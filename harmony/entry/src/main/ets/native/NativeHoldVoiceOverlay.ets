/**
 * 模块职责：渲染“按住说话”（Hold-to-Talk）全宽底部极光渐变与 41 柱实时声波动态反馈蒙层组件。
 * 调用链与依赖：上游由聊天输入栏长按语音录制手势控制挂载，传入 `active`、`transcribing`（转写识别中）、`canceling`（上滑取消态）及归一化音量 `level`；无下游业务依赖。
 * 核心约束：
 * 1. 零手势拦截：外层设置 `HitTestMode.None`，确保不抢占底部输入栏持续跟踪的手指滑动与抬起事件。
 * 2. 定时器严密回收：仅在 `active === true` 期间启动 33ms（~30fps）相位推进定时器，`active` 变假或 `aboutToDisappear` 时立即 `clearInterval`。
 */

/**
 * 原生按住说话极光声波覆盖层组件。
 */
@Component
export struct NativeHoldVoiceOverlay {
  @Prop @Watch('onActiveChanged') active: boolean = false;
  @Prop transcribing: boolean = false;
  @Prop canceling: boolean = false;
  @Prop level: number = 0;
  @Prop locale: string = 'zh_CN';

  @State private tick: number = 0;
  private animTimer: number = -1;
  private readonly barIndices: number[] = [
    0, 1, 2, 3, 4, 5, 6, 7, 8, 9,
    10, 11, 12, 13, 14, 15, 16, 17, 18, 19,
    20, 21, 22, 23, 24, 25, 26, 27, 28, 29,
    30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40,
  ];

  aboutToAppear(): void {
    this.onActiveChanged();
  }

  aboutToDisappear(): void {
    this.stopWaveTimer();
  }

  private onActiveChanged(): void {
    if (this.active) {
      this.startWaveTimer();
    } else {
      this.stopWaveTimer();
    }
  }

  private startWaveTimer(): void {
    if (this.animTimer >= 0) return;
    this.animTimer = setInterval(() => {
      if (this.active) {
        this.tick = (this.tick + 1) % 10000;
      } else {
        this.stopWaveTimer();
      }
    }, 33);
  }

  private stopWaveTimer(): void {
    if (this.animTimer >= 0) {
      clearInterval(this.animTimer);
      this.animTimer = -1;
    }
  }

  private isEn(): boolean {
    return this.locale.toLowerCase().startsWith('en');
  }

  private captionText(): string {
    if (this.transcribing) {
      return this.isEn() ? 'Recognizing…' : '识别中';
    }
    if (this.canceling) {
      return this.isEn() ? 'Release to cancel' : '松开手指，取消发送';
    }
    return this.isEn() ? 'Release to send, slide up to cancel' : '松手发送，上滑取消';
  }

  private barHeight(index: number): number {
    const half = 20.0;
    const normDist = Math.abs(index - half) / half;
    const envelope = Math.exp(-2.6 * normDist * normDist);
    const minH = 3.2;
    const maxH = 32.0;
    const phase1 = this.tick * 0.22;
    const phase2 = this.tick * 0.14;

    if (this.transcribing) {
      const shimmer = 0.5 + 0.5 * Math.sin(phase1 * 0.75 - index * 0.32);
      return minH + 8.0 * envelope * shimmer;
    }
    const clampedLevel = Math.min(1.0, Math.max(0.12, this.level));
    const w1 = Math.abs(Math.sin(phase1 + index * 0.48));
    const w2 = Math.abs(Math.cos(phase2 - index * 0.31));
    const combined = 0.58 * w1 + 0.42 * w2;
    const dyn = (0.22 + 0.78 * clampedLevel) * combined;
    return Math.min(maxH, minH + (maxH - minH) * envelope * dyn);
  }

  private barOpacity(index: number): number {
    const half = 20.0;
    const normDist = Math.abs(index - half) / half;
    return Math.min(0.95, Math.max(0.18, 1.0 - normDist * 0.78));
  }

  build() {
    if (this.active) {
      Stack({ alignContent: Alignment.Bottom }) {
        // Multi-stop bottom glowing blue (or coral cancel) aurora gradient
        Column()
          .width('100%')
          .height('100%')
          .linearGradient({
            angle: 180,
            colors: this.canceling
              ? [
                  ['#002E070A', 0.0],
                  ['#1F2E070A', 0.32],
                  ['#6B3B0A10', 0.58],
                  ['#D18F1D24', 0.82],
                  ['#FFE0353B', 1.0],
                ]
              : [
                  ['#00051136', 0.0],
                  ['#1F051136', 0.32],
                  ['#7306184D', 0.58],
                  ['#DB0E38A8', 0.82],
                  ['#FF2160FF', 1.0],
                ],
          })

        Column({ space: 26 }) {
          Text(this.captionText())
            .fontSize(14)
            .fontWeight(FontWeight.Normal)
            .fontColor(this.canceling ? '#FFD9D9' : '#C7FFFFFF')

          Row({ space: 3.6 }) {
            ForEach(this.barIndices, (idx: number) => {
              Row()
                .width(2.3)
                .height(this.barHeight(idx))
                .borderRadius(1.2)
                .backgroundColor(Color.White)
                .opacity(this.barOpacity(idx))
            }, (idx: number): string => idx.toString())
          }
          .height(36)
          .alignItems(VerticalAlign.Center)
          .justifyContent(FlexAlign.Center)
        }
        .width('100%')
        .alignItems(HorizontalAlign.Center)
        .padding({ bottom: 68 })
      }
      .width('100%')
      .height(340)
      .hitTestBehavior(HitTestMode.None)
    }
  }
}
