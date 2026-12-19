/**
 * 模块职责：渲染 RankChord 通行证内嵌登录表单组件（支持“邮箱验证码自动注册/登录”、“密码登录”与“TOTP / 邮箱两步验证 MFA”完整交互流）。
 * 调用链与依赖：上游由欢迎引导页（`NativeOnboarding.ets`）与设置页账号登录弹窗挂载；下游依赖 `NativeRankChordAccount.ets`、`NativeImmersiveUI.ets` 与 `NativeLocation.ets`。
 * 核心约束：
 * 1. 倒计时定时器托管：`aboutToAppear` 启动每秒递减冷却计时器，`aboutToDisappear` 必须 `clearInterval` 释放。
 * 2. 智能交互衔接：当密码登录返回 `password_not_set` 且输入为邮箱时自动预填至邮箱验证码页；当 MFA 令牌过期（`invalid_mfa_token` / `mfa_expired`）时自动退回一级登录视图。
 */
import { common } from '@kit.AbilityKit';
import { NATIVE_CARD_CLICK_EFFECT, triggerNativeHaptic } from './NativeImmersiveUI';
import { NativeLocale } from './NativeLocation';
import {
  NativeRankChordApiError,
  NativeRankChordController,
  NativeRankChordMfaChallenge,
  NativeRankChordSession,
  RANKCHORD_ACCOUNT_ORIGIN,
} from './NativeRankChordAccount';

type RankChordTab = 'email' | 'password';

/**
 * RankChord 账号双模（邮箱验证码 / 密码 + MFA）原生登录表单组件。
 */
@Component
export struct NativeRankChordLoginForm {
  @Prop locale: NativeLocale = 'zh-CN';
  @Prop compact: boolean = false;
  @Prop fontScale: number = 1;
  @State private tab: RankChordTab = 'email';
  @State private email: string = '';
  @State private otpCode: string = '';
  @State private identifier: string = '';
  @State private password: string = '';
  @State private cooldown: number = 0;
  @State private sendingCode: boolean = false;
  @State private submitting: boolean = false;
  @State private errorText: string = '';
  @State private mfa: NativeRankChordMfaChallenge | null = null;
  @State private mfaMethod: string = 'totp';
  @State private mfaCode: string = '';
  @State private mfaCooldown: number = 0;
  private countdownTimer: number = -1;
  private controller: NativeRankChordController = new NativeRankChordController();
  onAuthenticated: (session: NativeRankChordSession, isNewUser: boolean) => Promise<void> = async () => {};
  onOpenLink: (url: string) => void = () => {};
  onToast: (message: string) => void = () => {};

  aboutToAppear(): void {
    this.countdownTimer = setInterval(() => {
      if (this.cooldown > 0) this.cooldown--;
      if (this.mfaCooldown > 0) this.mfaCooldown--;
    }, 1000);
  }

  aboutToDisappear(): void {
    if (this.countdownTimer >= 0) {
      clearInterval(this.countdownTimer);
      this.countdownTimer = -1;
    }
  }

  private host(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private text(zh: string, en: string): string {
    return this.locale === 'zh-CN' ? zh : en;
  }

  private fontSize(size: number, compactSize: number = size): number {
    return (this.compact ? compactSize * 13 / 16 : size) * this.fontScale;
  }

  private errorMessage(err: Error): string {
    if (err instanceof NativeRankChordApiError) {
      if (err.code === 'network_error') {
        return this.text('网络异常，请检查你的网络状况', 'Network Error. Please check your network status.');
      }
      return err.message;
    }
    return err.message || this.text('请求失败，请稍后重试', 'Request failed. Please try again.');
  }

  private async sendEmailCode(): Promise<void> {
    const clean = this.email.trim();
    if (!clean || !clean.includes('@') || this.sendingCode || this.cooldown > 0) return;
    this.sendingCode = true;
    this.errorText = '';
    try {
      const res = await this.controller.sendEmailOtp(clean);
      this.cooldown = Math.max(1, res.cooldownSeconds);
      this.onToast(this.text('验证码已发送至邮箱，5 分钟内有效', 'Verification code sent (valid for 5 min)'));
    } catch (error) {
      this.errorText = this.errorMessage(error as Error);
    } finally {
      this.sendingCode = false;
    }
  }

  private async submitEmailLogin(): Promise<void> {
    const cleanEmail = this.email.trim();
    const cleanCode = this.otpCode.trim();
    if (!cleanEmail.includes('@') || cleanCode.length < 6 || this.submitting) return;
    this.submitting = true;
    this.errorText = '';
    try {
      const res = await this.controller.verifyEmailOtp(this.host(), cleanEmail, cleanCode, null);
      await this.onAuthenticated(res.session, res.isNewUser);
    } catch (error) {
      this.errorText = this.errorMessage(error as Error);
    } finally {
      this.submitting = false;
    }
  }

  private async submitPasswordLogin(): Promise<void> {
    const cleanId = this.identifier.trim();
    if (!cleanId || !this.password || this.submitting) return;
    this.submitting = true;
    this.errorText = '';
    try {
      const res = await this.controller.loginPassword(this.host(), cleanId, this.password, null);
      if (res.mfaRequired && res.challenge) {
        this.mfa = res.challenge;
        this.mfaMethod = res.challenge.methods.includes('totp') ? 'totp' : 'email';
        this.mfaCode = '';
        this.mfaCooldown = 0;
        return;
      }
      if (res.session) {
        await this.onAuthenticated(res.session, false);
      }
    } catch (error) {
      const err = error as Error;
      if (err instanceof NativeRankChordApiError && err.code === 'password_not_set' && cleanId.includes('@')) {
        this.email = cleanId;
      }
      this.errorText = this.errorMessage(err);
    } finally {
      this.submitting = false;
    }
  }

  private async sendMfaCode(): Promise<void> {
    if (!this.mfa || this.sendingCode || this.mfaCooldown > 0) return;
    this.sendingCode = true;
    this.errorText = '';
    try {
      const cd = await this.controller.sendMfaEmailCode(this.mfa.mfaToken);
      this.mfaCooldown = Math.max(1, cd);
      this.onToast(this.text('验证码已发送至邮箱，5 分钟内有效', 'Verification code sent (valid for 5 min)'));
    } catch (error) {
      this.errorText = this.errorMessage(error as Error);
    } finally {
      this.sendingCode = false;
    }
  }

  private async submitMfa(): Promise<void> {
    if (!this.mfa || this.mfaCode.trim().length < 6 || this.submitting) return;
    this.submitting = true;
    this.errorText = '';
    try {
      const session = await this.controller.verifyMfa(this.host(), this.mfa.mfaToken, this.mfaMethod, this.mfaCode, null);
      await this.onAuthenticated(session, false);
    } catch (error) {
      const err = error as Error;
      if (err instanceof NativeRankChordApiError &&
        (err.code === 'invalid_mfa_token' || err.code === 'mfa_expired')) {
        this.mfa = null;
      }
      this.errorText = this.errorMessage(err);
    } finally {
      this.submitting = false;
    }
  }

  @Builder
  private tabPill(label: string, active: boolean, onTap: () => void) {
    Button(label, { type: ButtonType.Capsule })
      .layoutWeight(1).height(32).fontSize(this.fontSize(13)).fontWeight(FontWeight.Medium)
      .fontColor(active ? $r('app.color.native_chat_primary') : $r('app.color.native_chat_secondary'))
      .backgroundColor(active ? $r('app.color.native_chat_bg') : Color.Transparent)
      .onClick(() => {
        triggerNativeHaptic('selection');
        onTap();
      })
  }

  build() {
    Column({ space: this.compact ? 8 : 10 }) {
      if (this.mfa) {
        Row() {
          Text(this.text('两步验证', 'Two-Factor Verification'))
            .fontSize(this.fontSize(15)).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.native_chat_primary')).layoutWeight(1)
          Button(this.text('返回', 'Back'), { buttonStyle: ButtonStyleMode.TEXTUAL })
            .fontSize(this.fontSize(13)).fontColor($r('app.color.native_chat_blue_text'))
            .onClick(() => {
              this.mfa = null;
              this.errorText = '';
            })
        }
        .width('100%')

        if (this.mfa.methods.length > 1) {
          Row({ space: 4 }) {
            this.tabPill(this.text('身份验证器', 'Authenticator'), this.mfaMethod === 'totp', () => {
              this.mfaMethod = 'totp';
              this.errorText = '';
            })
            this.tabPill(this.text('邮箱验证码', 'Email Code'), this.mfaMethod === 'email', () => {
              this.mfaMethod = 'email';
              this.errorText = '';
            })
          }
          .width('100%').padding(3).borderRadius(999).backgroundColor($r('app.color.native_chat_sidebar'))
        }

        Text(this.mfaMethod === 'totp'
          ? this.text('请输入身份验证器中的 6 位动态码', 'Enter the 6-digit code from your authenticator app')
          : this.text(`向 ${this.mfa.maskedEmail || this.identifier} 发送 6 位邮箱验证码`,
            `Send a 6-digit code to ${this.mfa.maskedEmail || this.identifier}`))
          .width('100%').fontSize(this.fontSize(12)).fontColor($r('app.color.native_chat_secondary'))

        Row({ space: 8 }) {
          TextInput({ text: this.mfaCode, placeholder: this.text('输入 6 位验证码', '6-digit verification code') })
            .layoutWeight(1).height(this.compact ? 36 : 44).type(InputType.Number).maxLength(6)
            .fontSize(this.fontSize(14)).backgroundColor(Color.Transparent)
            .fontColor($r('app.color.native_chat_primary')).placeholderColor($r('app.color.native_chat_caption'))
            .onChange((val: string) => {
              this.mfaCode = val.replace(/\D/g, '').slice(0, 6);
              if (this.errorText) this.errorText = '';
            })
            .onSubmit(() => { void this.submitMfa(); })
          if (this.mfaMethod === 'email') {
            Button(this.mfaCooldown > 0
              ? this.text(`${this.mfaCooldown}s 后重发`, `Resend (${this.mfaCooldown}s)`)
              : this.text('获取验证码', 'Send Code'), { buttonStyle: ButtonStyleMode.TEXTUAL })
              .fontSize(this.fontSize(13)).fontColor($r('app.color.native_chat_blue_text'))
              .enabled(!this.sendingCode && this.mfaCooldown === 0)
              .onClick(() => { void this.sendMfaCode(); })
          }
        }
        .width('100%').padding({ left: 16, right: 12 }).borderRadius(999)
        .border({ width: 1, color: $r('app.color.native_chat_stroke') })
        .backgroundColor($r('app.color.native_chat_sidebar'))

        if (this.errorText) {
          Text(this.errorText).width('100%').fontSize(this.fontSize(12))
            .fontColor($r('app.color.native_chat_error')).textAlign(TextAlign.Center)
        }

        Button(this.submitting ? this.text('登录中...', 'Signing in...') : this.text('验证并登录', 'Verify & Sign In'),
          { type: ButtonType.Capsule })
          .width('100%').height(this.compact ? 38 : 48).fontSize(this.fontSize(15)).fontWeight(FontWeight.Medium)
          .fontColor(Color.White).backgroundColor($r('app.color.native_chat_blue'))
          .clickEffect(NATIVE_CARD_CLICK_EFFECT)
          .enabled(!this.submitting && this.mfaCode.trim().length >= 6)
          .onClick(() => {
            triggerNativeHaptic('light');
            void this.submitMfa();
          })
      } else {
        Row({ space: 4 }) {
          this.tabPill(this.text('邮箱验证码', 'Email Code'), this.tab === 'email', () => {
            this.tab = 'email';
            this.errorText = '';
          })
          this.tabPill(this.text('密码登录', 'Password'), this.tab === 'password', () => {
            this.tab = 'password';
            this.errorText = '';
          })
        }
        .width('100%').padding(3).borderRadius(999).backgroundColor($r('app.color.native_chat_sidebar'))

        if (this.tab === 'email') {
          TextInput({ text: this.email, placeholder: this.text('输入邮箱地址（未注册将自动创建）', 'Email address (auto-registers if new)') })
            .width('100%').height(this.compact ? 36 : 46).type(InputType.Email).fontSize(this.fontSize(14))
            .borderRadius(999).border({ width: 1, color: $r('app.color.native_chat_stroke') })
            .backgroundColor($r('app.color.native_chat_sidebar')).fontColor($r('app.color.native_chat_primary'))
            .placeholderColor($r('app.color.native_chat_caption')).padding({ left: 16, right: 16 })
            .onChange((val: string) => {
              this.email = val;
              if (this.errorText) this.errorText = '';
            })

          Row({ space: 8 }) {
            TextInput({ text: this.otpCode, placeholder: this.text('输入 6 位验证码', '6-digit verification code') })
              .layoutWeight(1).height(this.compact ? 36 : 46).type(InputType.Number).maxLength(6)
              .fontSize(this.fontSize(14)).backgroundColor(Color.Transparent)
              .fontColor($r('app.color.native_chat_primary')).placeholderColor($r('app.color.native_chat_caption'))
              .onChange((val: string) => {
                this.otpCode = val.replace(/\D/g, '').slice(0, 6);
                if (this.errorText) this.errorText = '';
              })
              .onSubmit(() => { void this.submitEmailLogin(); })

            Button(this.cooldown > 0
              ? this.text(`${this.cooldown}s 后重发`, `Resend (${this.cooldown}s)`)
              : this.text('获取验证码', 'Send Code'), { buttonStyle: ButtonStyleMode.TEXTUAL })
              .fontSize(this.fontSize(13)).fontColor($r('app.color.native_chat_blue_text'))
              .enabled(!this.sendingCode && this.cooldown === 0 && this.email.trim().includes('@'))
              .onClick(() => { void this.sendEmailCode(); })
          }
          .width('100%').padding({ left: 16, right: 10 }).borderRadius(999)
          .border({ width: 1, color: $r('app.color.native_chat_stroke') })
          .backgroundColor($r('app.color.native_chat_sidebar'))

          if (this.errorText) {
            Text(this.errorText).width('100%').fontSize(this.fontSize(12))
              .fontColor($r('app.color.native_chat_error')).textAlign(TextAlign.Center)
          }

          Button(this.submitting ? this.text('登录中...', 'Signing in...') : this.text('登录 / 注册', 'Continue'),
            { type: ButtonType.Capsule })
            .width('100%').height(this.compact ? 38 : 48).fontSize(this.fontSize(15)).fontWeight(FontWeight.Medium)
            .fontColor(Color.White).backgroundColor($r('app.color.native_chat_blue'))
            .clickEffect(NATIVE_CARD_CLICK_EFFECT)
            .enabled(!this.submitting && this.email.trim().includes('@') && this.otpCode.trim().length >= 6)
            .onClick(() => {
              triggerNativeHaptic('light');
              void this.submitEmailLogin();
            })
        } else {
          TextInput({ text: this.identifier, placeholder: this.text('输入邮箱或用户名', 'Email or username') })
            .width('100%').height(this.compact ? 36 : 46).type(InputType.Normal).fontSize(this.fontSize(14))
            .borderRadius(999).border({ width: 1, color: $r('app.color.native_chat_stroke') })
            .backgroundColor($r('app.color.native_chat_sidebar')).fontColor($r('app.color.native_chat_primary'))
            .placeholderColor($r('app.color.native_chat_caption')).padding({ left: 16, right: 16 })
            .onChange((val: string) => {
              this.identifier = val;
              if (this.errorText) this.errorText = '';
            })

          TextInput({ text: this.password, placeholder: this.text('输入密码', 'Password') })
            .width('100%').height(this.compact ? 36 : 46).type(InputType.Password).fontSize(this.fontSize(14))
            .borderRadius(999).border({ width: 1, color: $r('app.color.native_chat_stroke') })
            .backgroundColor($r('app.color.native_chat_sidebar')).fontColor($r('app.color.native_chat_primary'))
            .placeholderColor($r('app.color.native_chat_caption')).padding({ left: 16, right: 16 })
            .showPasswordIcon(true)
            .onChange((val: string) => {
              this.password = val;
              if (this.errorText) this.errorText = '';
            })
            .onSubmit(() => { void this.submitPasswordLogin(); })

          if (this.errorText) {
            Text(this.errorText).width('100%').fontSize(this.fontSize(12))
              .fontColor($r('app.color.native_chat_error')).textAlign(TextAlign.Center)
          }

          Button(this.submitting ? this.text('登录中...', 'Signing in...') : this.text('登录', 'Sign In'),
            { type: ButtonType.Capsule })
            .width('100%').height(this.compact ? 38 : 48).fontSize(this.fontSize(15)).fontWeight(FontWeight.Medium)
            .fontColor(Color.White).backgroundColor($r('app.color.native_chat_blue'))
            .clickEffect(NATIVE_CARD_CLICK_EFFECT)
            .enabled(!this.submitting && !!this.identifier.trim() && !!this.password)
            .onClick(() => {
              triggerNativeHaptic('light');
              void this.submitPasswordLogin();
            })
        }

        Row({ space: 4 }) {
          Text(this.text('登录即表示同意', 'Agree to'))
            .fontSize(this.fontSize(11)).fontColor($r('app.color.native_chat_action'))
          Text(this.text('服务条款', 'Terms'))
            .fontSize(this.fontSize(11)).fontColor($r('app.color.native_chat_blue_text'))
            .onClick(() => { this.onOpenLink(`${RANKCHORD_ACCOUNT_ORIGIN}/terms`); })
          Text(this.text('与', '&'))
            .fontSize(this.fontSize(11)).fontColor($r('app.color.native_chat_action'))
          Text(this.text('隐私政策', 'Privacy'))
            .fontSize(this.fontSize(11)).fontColor($r('app.color.native_chat_blue_text'))
            .onClick(() => { this.onOpenLink(`${RANKCHORD_ACCOUNT_ORIGIN}/privacy`); })
        }
        .width('100%').justifyContent(FlexAlign.Center)
      }
    }
    .width('100%')
  }
}
