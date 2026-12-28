/**
 * The system hands off to a single native star, then the blue profile and Lumen wordmark.
 * Keep the login form and restored conversation mounted under the cover throughout the handoff.
 */
@Component
export struct NativeNuwaLaunch {
  @Prop @Watch('scheduleExit') ready: boolean = false;
  @Prop onboarding: boolean = true;
  @Prop compact: boolean = false;
  @Prop landingX: number = 0;
  onFinish: () => void = (): void => {};
  @State private appeared: boolean = false;
  @State private moved: boolean = false;
  @State private faded: boolean = false;
  private born: number = 0;
  private exitTimer: number = -1;
  private introTimer: number = -1;
  private fadeTimer: number = -1;

  aboutToAppear(): void {
    this.born = Date.now();
    this.introTimer = setTimeout((): void => {
      this.getUIContext().animateTo({ duration: 275, curve: Curve.EaseOut }, (): void => { this.appeared = true; });
    }, 40);
    this.scheduleExit();
  }

  aboutToDisappear(): void {
    clearTimeout(this.exitTimer);
    clearTimeout(this.introTimer);
    clearTimeout(this.fadeTimer);
  }

  private scheduleExit(): void {
    if (!this.ready || !this.born || this.exitTimer !== -1) return;
    const hold = this.onboarding ? 385 : 275;
    this.exitTimer = setTimeout((): void => {
      this.getUIContext().animateTo({ duration: this.onboarding ? 340 : 260, curve: Curve.EaseInOut }, (): void => {
        this.moved = true;
      });
      this.fadeTimer = setTimeout((): void => {
        this.getUIContext().animateTo({ duration: 210, curve: Curve.EaseOut,
          onFinish: (): void => this.onFinish() }, (): void => { this.faded = true; });
      }, this.onboarding ? 145 : 90);
    }, Math.max(0, hold - (Date.now() - this.born)));
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      Column({ space: 16 }) {
        Stack() {
          Image($r('app.media.native_nuwa_profile')).width('100%').height('100%').objectFit(ImageFit.Contain)
            .opacity(this.appeared && !(this.moved && this.onboarding) ? 1 : 0).draggable(false)
          Image($r('app.media.native_welcome_logo')).width('100%').height('100%')
            .borderRadius(this.compact ? 24 : 34).opacity(this.moved && this.onboarding ? 1 : 0).draggable(false)
          Image($r('app.media.native_nuwa_star')).width(38).height(38).opacity(this.appeared ? 0 : 1)
            .scale(this.appeared ? { x: 0.4, y: 0.4 } : { x: 1, y: 1 })
            .translate({ x: this.appeared ? 10 : 0, y: this.appeared ? -30 : 0 })
        }.width(this.compact ? 98 : 140).height(this.compact ? 98 : 140)
        Image($r('app.media.native_nuwa_lumen')).width(this.compact ? 92 : 124).aspectRatio(2559 / 789)
          .opacity(this.appeared && (!this.moved || this.onboarding) ? 1 : 0)
          .translate({ y: this.appeared ? 0 : 8 }).accessibilityText('Nuwa')
      }
      .scale(this.moved ? { x: 0.66, y: 0.66 } : this.appeared ? { x: 1, y: 1 } : { x: 0.88, y: 0.88 })
      .translate({
        x: this.moved && this.onboarding ? this.landingX : 0,
        y: this.moved ? (this.onboarding ? (this.landingX ? 4 : -54) : -20) : -12,
      })
    }
    .width('100%').height('100%').backgroundColor($r('app.color.native_chat_bg'))
    .opacity(this.faded ? 0 : 1).hitTestBehavior(HitTestMode.Block)
  }
}
