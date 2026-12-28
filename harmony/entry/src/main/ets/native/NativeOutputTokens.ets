/** 单次主回复的可配置输出范围。未配置或超出范围时保留各渠道的默认策略。 */
export const NATIVE_MIN_OUTPUT_TOKENS = 256;
export const NATIVE_MAX_OUTPUT_TOKENS = 131_072;

export function normalizedNativeOutputTokens(value: number | undefined): number | undefined {
  return typeof value === 'number' && value >= NATIVE_MIN_OUTPUT_TOKENS && value <= NATIVE_MAX_OUTPUT_TOKENS
    ? Math.floor(value) : undefined;
}
