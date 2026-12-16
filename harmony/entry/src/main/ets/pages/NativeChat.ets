import { nativeIconTint } from '../native/NativeIconTint';
import { NativeMessageCopyButton } from '../native/NativeMessageCopyButton';
import { NativeReadAloudIndicator } from '../native/NativeReadAloudIndicator';
import {
  NativeDocumentCard, NATIVE_DOCUMENT_CARD_HEIGHT, NATIVE_DOCUMENT_CARD_WIDTH,
} from '../native/NativeDocumentCard';
import { abilityAccessCtrl, bundleManager, common, ConfigurationConstant, Permissions, wantConstant } from '@kit.AbilityKit';
import { displaySync } from '@kit.ArkGraphics2D';
import { pasteboard } from '@kit.BasicServicesKit';
import { FrameCallback, KeyboardAvoidMode, LengthMetrics, window } from '@kit.ArkUI';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { KeyCode } from '@kit.InputKit';
import { inputMethod } from '@kit.IMEKit';
import { url, util } from '@kit.ArkTS';
import { preferences } from '@kit.ArkData';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { webview } from '@kit.ArkWeb';
import { filePreview } from '@kit.PreviewKit';
import {
  CollaborationServiceFilter, CollaborationServiceStateDialog, createCollaborationServiceMenuItems,
} from '@kit.ServiceCollaborationKit';
import { NUWA_MAIN_WINDOW_ID_KEY, NUWA_SYSTEM_FONT_SCALE_KEY } from '../entryability/EntryAbility';
import {
  ImmersiveComposerModifier, ImmersiveGlassCapsuleModifier, ImmersiveGlassControlModifier, ImmersiveSurfaceModifier,
  isImmersiveMaterialAvailable, NATIVE_CARD_CLICK_EFFECT, NATIVE_ICON_CLICK_EFFECT, NATIVE_PILL_CLICK_EFFECT,
  nativeActionButtonTransition, nativeDialogTransition, nativeDrawerSpringCurve, nativeFloatingBarTransition,
  nativeSheetSpringCurve, nativeSideSheetTransition, nativeSpringCurve, setNativeHapticEnabled, triggerNativeHaptic,
} from '../native/NativeImmersiveUI';
import {
  exportMarkdownDocument, NativeIncomingSharePayload, NativeProximityShareCoordinator, NUWA_INCOMING_SHARE_SEQ_KEY,
  publishIncomingSharePayload, saveCollaborationBufferToUri, shareSessionsWithSystemPanel, shareSessionWithSystemPanel,
  takePendingIncomingSharePayloads,
} from '../native/NativeHarmonyShare';
import {
  NUWA_CONTINUATION_SEQ_KEY, takePendingNativeContinuation, updateNativeContinuationSnapshot,
} from '../native/NativeContinuity';
import {
  clearNativeOpenAIFileCapability, DEFAULT_GEMINI_BASE_URL, DEFAULT_GEMINI_MODEL,
  getNativeOpenAIFileCapability, getNativeOpenAISearchMode,
  canSendNativeFileRef, isDeepSeekOfficialNativeHost, limitNativeRequestImages, markNativeOpenAIThinkingUnsupported,
  MAX_NATIVE_REQUEST_IMAGES, NativeChatClient, NativeChatConfig, NativeChatFileRef,
  NativeChatMessage, NativeModelError, NativeOpenAIFileBlockStyle, NativeOpenAISearchMode,
  NativeReplyOutcome, nextNativeOpenAISearchFallback, setNativeOpenAIFileCapability,
  setNativeOpenAISearchMode, shouldIncludeNativeOpenAIThinking, usesExtendedNativeRequest,
} from '../native/NativeChatClient';
import { loadNativeAccount, saveNativeAccount } from '../native/NativeAccountStore';
import { allowsKeylessNativeApi, NativeApiCredential, verifyNativeApiCredential } from '../native/NativeApiCredential';
import { NativeDataSettings, NativeMigrationChoiceModel, NativeMigrationChoices } from '../native/NativeDataSettings';
import { NativeSpeechSettings } from '../native/NativeSpeechSettings';
import { NativeFeedbackReport } from '../native/NativeFeedbackReport';
import { recordNativeFeedbackLog } from '../native/NativeFeedbackService';
import { NativeHistoryPublishedError } from '../native/NativeFileSystem';
import { NativeDeepSeekAccount, NativeDeepSeekAccountController,
  NativeDeepSeekExchangeError } from '../native/NativeDeepSeekAccount';
import { NativeOAuthLoopbackServer } from '../native/NativeOAuthLoopbackServer';
import { nativeCredentialError, NativeOnboarding, NativeOnboardingView } from '../native/NativeOnboarding';
import {
  attachmentMime, canInlineNativeGeminiBinaryFile, canInlineNativeTextFile, NativeAttachment, NativeAttachmentQuota,
  NativeAttachmentUploadError, NativeAttachmentValidationError, NativeChatAttachments, usesRankAIFileLimit,
  validateNativeAttachmentBytes,
} from '../native/NativeChatAttachments';
import {
  hasNativeClipboardAttachments, NativeClipboardAttachments, readNativeAttachmentClipboard, releaseNativeAttachmentClipboard,
} from '../native/NativeAttachmentClipboard';
import {
  hasNativeAttachmentDropType, hasNativeBackupDropType, NATIVE_ATTACHMENT_DROP_TYPES, NATIVE_COMPOSER_DROP_TYPES,
  nativeBackupDropUri, readNativeAttachmentDrop,
} from '../native/NativeAttachmentDrop';
import {
  commitChatBackup, hydrateImportedAttachment, importedAttachmentOriginalPath, importedAttachmentOriginalUri,
  importedAttachmentPreview, mergeChatBackup, NativeBackupMergeResult,
  NativeChatBackup, nativeArchivedReplyTemplate, NATIVE_BACKUP_UNREADABLE_CONVERSATION, resolveImportedAttachmentPreview,
} from '../native/NativeChatBackup';
import { NativeAvifImage } from '../native/NativeAvifImage';
import { NATIVE_AVIF_PREVIEW_SUFFIX } from '../native/NativeAvifPreview';
import { isBackupSpaceError } from '../native/NativeBackupFiles';
import {
  NativeChatCitation, NativeChatSource, NativeChatSources, nativeSearchResults, safeNativeSourceUrl,
} from '../native/NativeChatSources';
import { NativeSourcesPanel } from '../native/NativeSourcesPanel';
import { NativeSourceThumbnails } from '../native/NativeSourceLogo';
import { NativeLinkBrowser } from '../native/NativeLinkBrowser';
import { NativeHoldVoiceOverlay } from '../native/NativeHoldVoiceOverlay';
import {
  cleanupCapturedCameraPhoto, NativeCapturedCameraPhoto, NativeInlineCameraCard, pickSystemCameraPhotoUri,
} from '../native/NativeInlineCamera';
import { NativeToolTimeline, NativeToolTimelineStep, NativeToolTimelineView } from '../native/NativeToolTimeline';
import { NativeStandaloneThinkingPanel, NativeToolTimelinePanel } from '../native/NativeToolTimelinePanel';
import { NativeActivityShimmerText, NativeThinkingSparkles } from '../native/NativeThinkingSparkles';
import { flushNativeChatStorage, NativeChatStorage, registerNativePersistenceFlusher } from '../native/NativeChatStorage';
import { clearNativeCodeHighlightCache } from '../native/NativeCodeHighlightQueue';
import { NativeConversationCache } from '../native/NativeConversationCache';
import {
  getEffectiveHarmonyVisualTier, isHarmonyLowPerfDevice, NativeVisualEffectMode, onHarmonyLowMemory,
  resolveHarmonyVisualTier, setHarmonyVisualEffectMode,
} from '../native/NativeDevicePerf';
import {
  appendBranch, branchConversation, createConversation, createConversationMessage, deleteConversations, groupConversations,
  messageVersions, NativeCompactionSpan, NativeConversation, NativeConversationGroup, NativeConversationMessage,
  NativeConversationState, renameConversation, replaceConversationAttachment, selectConversation, selectMessageVersion,
  setConversationAutoCompact, setConversationsPinned, toggleConversationPin,
  unloadedConversation, updateConversationCompactions, updateConversationMessage, upsertConversation, visibleMessages,
} from '../native/NativeConversation';
import { mergeNativeRequestUsage, NativeMessageUsage } from '../native/NativeRequestUsage';
import {
  buildFilteredConversationForRounds, buildNativeSessionHandoffText, clearNativeTokenEstimateCache,
  disableAllNativeCompactionSpans,
  disableNativeCompactionSpan, emptyNativeContextStats, enableDisabledNativeCompactionSpans,
  estimateNativeTextTokens, exportSelectedNativeRoundsMarkdown, extractNativeContextRounds, inspectNativeContextStats,
  NativeCompactionBlockResult, NativeCompactionCommitGuard, NativeCompactionFailure, NativeCompactionOutcome,
  NativeCompactionProgress, NativeCompactionRunner, NativeCompactionTarget, nativeContextDiagnostics, nativeRequestDiagnostics,
  NativeContextStats, nativeContextStatusColor, PROACTIVE_1M_TOKEN_THRESHOLD, projectNativeContextItems,
  recallNativeRelevantHistory, resolveActiveNativeCompactions, resolveNativeRecentPreviousSummaries,
  selectAutoNativeCompactionTargets, selectBatchNativeCompactionTargets, shouldReleaseNative1MMode,
  toNativeCompactionMessagePair,
  updateNativeCompactionSummary,
} from '../native/NativeContextCompaction';
import {
  NativeCompactionTimelineCard, NativeContextMemorySheet, NativeRecalledMemoryPill,
} from '../native/NativeContextMemorySheet';
import { NativeMarkdown } from '../native/NativeMarkdown';
import { clearNativeMarkdownBlockCache } from '../native/NativeMarkdownStructure';
import { NativeMathRendererHost } from '../native/NativeMathRendererHost';
import { NativeDraftStorage, NativeStoredDraft } from '../native/NativeDraftStorage';
import { CHAT_PAGE_SIZE, nativeMessageRange, NativeMessageList, NativeMessageRange, NativeMessageRow } from '../native/NativeMessageList';
import { nativeBranchControlsId, nativeBranchControlsTop, NativeBranchScrollAnchor } from '../native/NativeBranchScrollAnchor';
import { NativeMigrationPrompt } from '../native/NativeMigrationPrompt';
import { NativeMigrationIntent } from '../native/NativeMigrationStrategy';
import { hasPendingNativeMigration } from '../native/NativePendingMigration';
import { migrateNativeLegacyPreferences } from '../native/NativeLegacyPreferences';
import {
  markNativeLegacyWebMigrationDone, nativeLegacyWebMigrationDone, NativeLegacyWebData, NativeLegacyWebMigration,
} from '../native/NativeLegacyWebMigration';
import {
  describeNativeReplyFailure, nativeRefusalText, NativeFailedUpload, NativeReplyNotice,
} from '../native/NativeReplyNotice';
import { nativeReplyPrefillBlocks, NativePrefillBlock } from '../native/NativeReplyPrefill';
import { isOfficialNativeReadLinkRoute, NativeReadLink, NativeReadLinkCollector, useNativeReadLink } from '../native/NativeReadLinks';
import {
  createNativeLatestReminder, defaultNativeLocale, nativeCityOptions, NativeLocale, NativeLocationOption,
  nativeProvinceOptions, nativeRegionOptions, NativeUserLocation, usesChineseLocationPicker,
} from '../native/NativeLocation';
import {
  NATIVE_CHAT_FONT_SIZES, NATIVE_PROVIDER_PRESETS, NativeApiCredentialDraft, NativeApiProtocol, NativeProviderPreset,
  NativeSettings, NativeSettingsController, RANKAI_API_KEY, RANKAI_BASE_URL, RANKAI_MODEL,
} from '../native/NativeSettings';
import {
  NativeBillingEstimate, NativeCoinsOutlineIcon, NativeReplyBillingSheet, estimateNativeReplyBilling,
  resolveNativeBillingSource,
} from '../native/NativeReplyBilling';
import {
  createSidebarRows, createSidebarSections, filterLargeSidebar, filterSidebarGroups, NativeSidebarRow, NativeSidebarSearch,
  NativeSidebarSection, NativeSidebarSession, normalizeSidebarQuery, SIDEBAR_HISTORY_PAGE_SIZE, visibleSidebarRowIndex,
} from '../native/NativeSidebarHistory';
import {
  groupLargeSidebar, partitionSidebarSessions, sidebarSearchGroups, SIDEBAR_SYNC_LIMIT,
} from '../native/NativeSidebarDirectory';
import type { NativeSearchHit } from '../native/NativeSearchText';
import { NativeSearchIndexStore } from '../native/NativeSearchIndex';
import { hydrateSearchPage, searchHistory } from '../native/NativeHistorySearch';

import { NativeBalanceRequest, NativeBalanceStore, NativeDeepSeekBalance, NativeGrantedCreditLot } from '../native/NativeProviderBalance';
import {
  formatRankChordLotExpiry, isRankAIDailyGrantMode, loadNativeRankChordSession, NativeRankChordController,
  NativeRankChordSession, RANKCHORD_ACCOUNT_ORIGIN, rankChordDisplayName, saveNativeRankChordSession,
} from '../native/NativeRankChordAccount';
import { NativeRankAIBalanceView } from '../native/NativeRankAIBalance';
import { NativeRankChordLoginForm } from '../native/NativeRankChordLogin';
import {
  checkNativeUpdate, fetchNativeReleaseHistory, getNativeCurrentVersion, isUpdateSnoozed, NativeReleaseHistoryItem,
  NativeUpdateCheck, NativeUpdatePreferences, NativeUpdateSchedule, UPDATE_POLL_MS, UPDATE_RESUME_MS,
} from '../native/NativeUpdates';
import { NativeUpdateDialog, NativeUpdateDialogModel } from '../native/NativeUpdateDialog';
import { NativeDeleteDialog, NativeDeleteDialogModel, NativeDeleteMode } from '../native/NativeDeleteDialog';
import { importNativeLink } from '../native/NativeShareImport';
import { openNuwaPrivacyPolicy } from '../native/PrivacyPolicy';
import { HarmonySpeechRecognition } from '../speech/HarmonySpeechRecognition';
import { HarmonyTextToSpeech } from '../speech/HarmonyTextToSpeech';
import {
  HarmonySpeechEngine, HarmonySpeechOptions, HarmonySpeechVoice, isCloudAsrAvailable, isCloudTtsAvailable,
} from '../speech/HarmonySpeechOptions';
import {
  buildCharacterSystemPrompt, buildCreationDirectorSystemPrompt, buildDirectorTurnKnowledgePrefix,
  buildDynamicCharacterKnowledgePrefix, buildMemoryExtractionPrompts, buildVisionExtractionPrompts,
  CharacterCard, CharacterInvocationRecord, CharacterMemoryEntry, CharacterStudioSnapshot,
  combinedCharacterPersona, createEmptyStudioSnapshot, CreationGroup, deleteCharacterInSnapshot,
  deleteGroupInSnapshot, deleteMemoryInSnapshot, deleteWorldbookInSnapshot, exportAllStudioDataJson,
  exportProjectPackageJson, extractCharacterCalls, generateStudioId, ImportedCharacterDraft,
  importProjectOrWorldbookJson, importStudioPayloadIntoSnapshot, isPngBytes, isZipBytes,
  matchCharacterInCast, parseAiVisionCardJson, parseCharacterCardJson, parseCharxBytes,
  parseMemoryMutationsJson, parsePngCardBytes, retrieveLocalKnowledge, retrievalMatchedLoreTitles,
  resolveStudioBindings, SessionCreationBinding, splitCharacterChatBubbles, StudioPackagePayload,
  splitStreamingCharacterBubbles, StreamingCharacterBubbles, upsertCharacterInSnapshot,
  upsertGroupInSnapshot, upsertMemoryInSnapshot, upsertWorldbookInSnapshot,
  visibleDirectorStreamPrefix, WorldbookEntry,
} from '../native/NativeCharacterStudio';
import { MAX_STUDIO_BACKUP_BYTES, NativeCharacterStudioStorage } from '../native/NativeCharacterStudioStorage';
import {
  NativeCharacterAvatar, NativeCharacterInvocationCards, NativeCharacterStudioSheet,
  NativeCharacterTypingBubble, NativeCreationProjectSheet,
} from '../native/NativeCharacterStudioSheets';

interface NativeReply {
  sessionId: string;
  message: NativeConversationMessage;
  client: NativeChatClient;
  stopped: boolean;
  uploadingIds: string[];
  attachmentBinding: string;
  transientRecallBlock?: string;
  uploadQuotaShown?: boolean;
  stopPreparing?: () => void;
  autoCompaction?: NativeCompactionRunner;
  outboundDraft?: NativeDraft;
  usageBeforeRequest?: NativeMessageUsage;
  requestRevision?: number;
  compactionBatch?: string;
  reportedInput?: number;
  resumeRetry?: () => void;
  completion?: Promise<void>;
}

interface NativeMemoryExtraction {
  sessionId: string;
  client: NativeChatClient;
}

interface NativePreparedReplyFile {
  // Hydrating a ZIP image assigns a fresh local UUID. Map its outbound reference
  // to that ID rather than the immutable file ID in the source archive.
  attachmentId?: string;
  file?: NativeChatFileRef;
  failure?: NativeFailedUpload;
}

interface NativeDraftAttachment {
  item: NativeAttachment;
  state: 'uploading' | 'ready' | 'failed';
  error: string;
  retryable?: boolean;
}

interface NativeDraft {
  text: string;
  files: NativeDraftAttachment[];
}

type ComposerToggle = 'thinking' | 'search';

interface NativeImagePreview {
  uri: string;
  originalPath: string;
}

interface NativeBadImageResolution {
  ids: string[];
  isCurrentTurn: boolean;
}

interface NativeSidebarScrollPosition {
  query: string;
  offset: number;
  sessionId: string;
  rowIndex: number;
}

const EMPTY_TIMELINE: NativeToolTimelineView = { steps: [], answer: '', answerOffset: 0 };
const MIGRATION_PREFERENCES = 'nuwa_native_migration';
const MIGRATION_USED_KEY = 'one_click_used';
const DEEPSEEK_DOCS_URL = 'https://api-docs.deepseek.com/zh-cn/';
const DELETE_FILE_DOCS_URL = 'https://api-docs.deepseek.com/api/delete-file';
const HISTORY_SAVE_RETRY_DELAYS = [1000, 2500];
const STREAM_CHECKPOINT_MS = 1500;
const USER_BUBBLE_HORIZONTAL_PADDING = 16;
const DRAFT_IMAGE_SIZE = 64;
const CHAT_STICKY_THRESHOLD = 40;
const CHAT_PAGE_THRESHOLD = 260;
const SIDEBAR_MENU_WIDTH = 124;
const SIDEBAR_MENU_TRIGGER_SIZE = 32;
const SIDEBAR_MENU_EDGE_INSET = 16;
const SIDEBAR_DESKTOP_WIDTH = 261;
const SIDEBAR_ROW_END_PADDING = 6;
const SIDEBAR_END_PADDING = 10;

class AfterRenderCallback extends FrameCallback {
  private readonly restore: () => void;

  constructor(restore: () => void) {
    super();
    this.restore = restore;
  }

  onIdle(_timeLeftInNano: number): void {
    this.restore();
  }
}

@Component
struct NativeAssistantMessageRow {
  @ObjectLink row: NativeMessageRow;
  @BuilderParam content: (message: () => NativeConversationMessage, index: number) => void;

  build() {
    this.content(() => this.row.message, this.row.index)
  }
}

@Entry
@Component
struct NativeChat {
  @State @Watch('syncHistoryViews') private history: NativeConversationState = { sessions: [], activeId: null };
  @State private earlierCount: number = 0;
  @State private laterCount: number = 0;
  @State private visibleMessageCount: number = 0;
  @State private messageActionsId: string = '';
  @State private hoveredMessageId: string = '';
  @State private settings: NativeSettings = {
    baseUrl: 'https://api.deepseek.com', model: 'deepseek-flash', apiKey: '', protocol: 'anthropic', authMode: 'api-key',
    credentialDraft: null,
    signedOut: false,
    theme: 'system', visualEffectMode: 'auto', chatFontSize: 16, followSystemFontSize: false, attachmentBinding: '',
    thinking: false, search: false, autoCompactEnabled: false, ttsMuted: true,
    speechEngine: 'auto', speechVoice: 'stella', hapticFeedback: true, alwaysExpandThinking: false, pullUpNewChat: true,
    migrationPromptHandled: false,
    desktopSidebarCollapsed: false,
    locale: defaultNativeLocale(), location: null,
  };
  @State private draft: string = '';
  @State private draftFiles: NativeDraftAttachment[] = [];
  @State private uploadQuotaText: string = '';
  @State private attachmentIntakeDraftId: string | null = null;
  @State private fileDropHint: 'attachment' | 'history' | null = null;
  @StorageProp(NUWA_SYSTEM_FONT_SCALE_KEY) private systemFontScale: number = 1.0;
  @State private imagePreview: NativeImagePreview | null = null;
  @State private imagePreviewZoomed: boolean = false;
  @State private imagePreviewScale: number = 1.0;
  @State private imagePreviewOffsetX: number = 0;
  @State private imagePreviewOffsetY: number = 0;
  private imagePreviewPinchStartScale: number = 1.0;
  private imagePreviewPanStartX: number = 0;
  private imagePreviewPanStartY: number = 0;
  @State private loaded: boolean = false;
  @State private retryingConversationIds: string[] = [];
  @State private status: string = '';
  @State private historySaveError: boolean = false;
  @State private drawerOpen: boolean = false;
  @State private drawerDrag: number = 0;
  @State private searchText: string = '';
  @State private sidebarRows: NativeSidebarRow[] = [];
  @State private sidebarSections: NativeSidebarSection[] = [];
  @State private selectedIds: string[] = [];
  @State private selecting: boolean = false;
  @State private settingsVisible: boolean = false;
  @State private settingsDragOffset: number = 0;
  @State private contextSheetVisible: boolean = false;
  @State private billingSheetVisible: boolean = false;
  @State private billingSheetEstimate: NativeBillingEstimate | null = null;
  @State private activeCompactSessionId: string = '';
  @State private activeCompactProgress: NativeCompactionProgress | null = null;
  private readonly compactionRunners: Map<string, NativeCompactionRunner> = new Map<string, NativeCompactionRunner>();
  private readonly compactionProgress = new Map<string, NativeCompactionProgress>();
  private readonly nextCompactionBatch = new Map<string, string>();
  @State private rcSession: NativeRankChordSession | null = null;
  @State private rcLoginVisible: boolean = false;
  @State private rcProfileVisible: boolean = false;
  @State private rcProfileNickname: string = '';
  @State private rcProfileSaving: boolean = false;
  @State private showSettingsKeyPlain: boolean = false;
  @State private visualTierRevision: number = 0;
  private readonly rcController: NativeRankChordController = new NativeRankChordController();
  private readonly settingsScroll = new Scroller();
  private settingsTouchDownAt: number = 0;
  private settingsDragStartedAt: number = 0;
  private settingsInnerScrolled: boolean = false;
  private unsubscribeLowMemory?: () => void;
  @State private migrationPromptVisible: boolean = false;
  @State private migrationChoice: NativeMigrationChoiceModel | null = null;
  private readonly migrationChoiceController = new CustomDialogController({
    builder: NativeMigrationChoices({
      model: this.$migrationChoice,
      onChoose: (intent: NativeMigrationIntent): void => { void this.openHistoryMigration(intent); },
    }),
    customStyle: true,
    alignment: DialogAlignment.Center,
    maskColor: '#5C000000',
    autoCancel: true,
    onWillDismiss: (action: DismissDialogAction): void => {
      this.closeMigrationChoice(false);
      action.dismiss();
    },
  });
  @State private voiceInputPhase: 'idle' | 'starting' | 'recording' | 'transcribing' = 'idle';
  @State private recordingSeconds: number = 0;
  @State private voiceLevel: number = 0;
  @State private composerToggleWidth: number = 0;
  @State private compactToolsOpen: boolean = false;
  @State private onboardingView: NativeOnboardingView = 'home';
  @State private account: NativeDeepSeekAccount | null = null;
  @State private balance: NativeDeepSeekBalance | null = null;
  @State private authorizing: boolean = false;
  private authorizationReturnToAccount: boolean = false;
  private authorizationSuccessPending: boolean = false;
  @State private storingAccount: boolean = false;
  @State private authorizationUrl: string = '';
  @State private authorizationInBrowser: boolean = false;
  @State private authorizationStatus: string = '';
  @State private authorizationRetry: boolean = false;
  @State private authAttempt: number = 0;
  @State private settingsSection: string = 'root';
  @State private settingsKey: string = '';
  @State private settingsKeyEditing: boolean = false;
  @State private settingsBase: string = '';
  @State private settingsModel: string = '';
  @State private settingsProtocol: NativeApiProtocol = 'openai';
  @State private settingsVerifying: boolean = false;
  @State private signingOut: boolean = false;
  @State private settingsError: string = '';
  @State private backupBusy: boolean = false;
  @State private historyImportProgress: string = '';
  @State private historyImportResult: string = '';
  @State private historyImportFailed: boolean = false;
  @State private shareImportVisible: boolean = false;
  @State private sourcePanelEntry: string = '';
  @State private panelSources: NativeChatSource[] = [];
  @State private chatLinkUrl: string = '';
  private chatLinkController = new webview.WebviewController();
  @State private appVersion: string = '';
  @State private checkingUpdate: boolean = false;
  @State private releaseNotes: NativeReleaseHistoryItem[] = [];
  @State private notesLoading: boolean = false;
  @State private notesError: boolean = false;
  @State private shareInput: string = '';
  @State private shareImportStage: string = '';
  @State private shareImportError: string = '';
  private committingHistoryImport: boolean = false;
  private deletingSessions: boolean = false;
  private deletingSessionIds = new Set<string>();
  private deleteSessionIds: string[] = [];
  @State private deleteNotice: NativeDeleteDialogModel | null = null;
  private readonly deleteNoticeController = new CustomDialogController({
    builder: NativeDeleteDialog({
      model: this.$deleteNotice,
      onCancel: () => { if (!this.deleteNotice?.busy) this.closeDeleteNotice(); },
      onConfirm: () => { void this.confirmDeleteSessions(); },
    }),
    customStyle: true,
    alignment: DialogAlignment.Center,
    maskColor: '#5C000000',
    autoCancel: true,
    onWillDismiss: (action: DismissDialogAction): void => {
      if (this.deleteNotice?.busy) return;
      this.closeDeleteNotice(false);
      action.dismiss();
    },
  });
  @State private renamingId: string = '';
  @State private editId: string = '';
  @State private renameText: string = '';
  @State private editText: string = '';
  private editorComposing: boolean = false;
  private editorFocusPending: string = '';
  private editorFocused: boolean = false;
  private editorKeyboardTimer: number = -1;
  private readonly messageEditor = new TextAreaController();
  private readonly composerEditor = new TextAreaController();
  private composerSelection: TextRange = {};
  private composerFocused: boolean = false;
  @State private replies: NativeReply[] = [];
  private readonly stoppedUploadReplies = new Map<NativeChatClient, NativeReply>();
  private replySuspendDelayId: number = -1;
  private replyKeepScreenOn: boolean = false;
  @State private recognitionId: string = '';
  @State private readingId: string = '';
  @State private readingState: 'idle' | 'loading' | 'playing' = 'idle';
  @State private viewportWidth: number = 390;
  @State private viewportHeight: number = 820;
  @State private inlineCameraOpen: boolean = false;
  @State private pendingInlinePhoto: NativeCapturedCameraPhoto | null = null;
  @State private holdVoiceMode: boolean = false;
  @State private holdVoiceCanceling: boolean = false;
  @State private holdBarMode: boolean = false;
  @State private holdBarPressing: boolean = false;
  private holdTouchTimer: number = -1;
  private holdTouchStartX: number = 0;
  private holdTouchStartY: number = 0;
  private holdTouchTriggered: boolean = false;
  private requestingMicPermission: boolean = false;
  // Viscous bottom pull-up to create a new chat & bottom-to-top push-up transition
  private readonly sessionsRequiring1M: Set<string> = new Set<string>();
  @State private pullUpRawVp: number = 0;
  @State private pullUpReady: boolean = false;
  private pullUpStartedAtBottom: boolean = false;
  private pullUpChargeStartMs: number = 0;
  private pullUpHoldTimer: number = -1;
  private pullUpInnerScrolledVp: number = 0;
  private pullUpInnerLatched: boolean = false;
  private pullUpActive: boolean = false;
  private pullUpTouchStartX: number = 0;
  private pullUpTouchStartY: number = 0;
  private pullUpLastY: number = 0;
  @State private isPushingUpNewChat: boolean = false;
  @State private pushUpProgress: number = 0;
  @State private pushUpStartOffsetVp: number = 0;
  @State private frozenOutgoingTitle: string = '';
  @State private contentAreaHeightVp: number = 760;
  private pushUpStartMs: number = 0;
  private pushUpSync?: displaySync.DisplaySync;
  private pushUpTimer: number = -1;
  private smoothScrollSync?: displaySync.DisplaySync;
  private smoothScrollTimer: number = -1;
  private smoothScrollMode: 'none' | 'top' | 'bottom' = 'none';
  private smoothScrollLastMs: number = 0;
  private smoothScrollElapsedSec: number = 0;
  private smoothScrollSpeed: number = 0;
  private smoothScrollLeapfrogged: boolean = false;
  private readonly pullUpArcCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  private pullUpArcReady: boolean = false;
  @State private composerTooltip: ComposerToggle | undefined = undefined;
  private hoveredComposerToggle?: ComposerToggle;
  private composerTooltipTimer: number = -1;

  private readonly storage = new NativeChatStorage();
  private readonly conversationCache = new NativeConversationCache();
  private historyWritesPending: number = 0;
  private streamCheckpointInFlight: boolean = false;
  private streamCheckpointPending: boolean = false;
  private settingsLoadedCleanly: boolean = false;
  private sidebarMetadataLoads: number = 0;
  private historySaveSequence: number = 0;
  private historyFullSaveSequence: number = 0;
  private historyFailedSaveSequence: number = 0;
  private historySaveRetryAttempt: number = 0;
  private historySaveRetryTimer: number = -1;
  private readonly draftStorage = new NativeDraftStorage();
  private readonly draftHistoryWrites = new Map<string, string>();
  private readonly draftUploadAttempts = new Map<string, string>();
  private readonly removedDraftFiles = new Map<string, NativeAttachment>();
  private draftStorageReady: boolean = false;
  private draftSaving: boolean = false;
  private draftDirty: boolean = false;
  private draftSaveTimer: number = -1;
  private uploadQuotaTimer: number = -1;
  private readonly settingsStore = new NativeSettingsController();
  private readonly updateSchedule = new NativeUpdateSchedule();
  private updatePreferences: NativeUpdatePreferences = { checkAt: 0, dismissedAt: 0, dismissedVersion: '' };
  private pendingUpdate: NativeUpdateCheck | null = null;
  @State private updateNotice: NativeUpdateDialogModel | null = null;
  private readonly updateNoticeController = new CustomDialogController({
    builder: NativeUpdateDialog({
      model: this.$updateNotice,
      onLater: () => { this.closeUpdateNotice(true); },
      onDownload: () => { this.openUpdateDestination(); },
    }),
    customStyle: true,
    alignment: DialogAlignment.Center,
    autoCancel: true,
    maskColor: '#5C000000',
    cancel: () => { this.closeUpdateNotice(true, false); },
  });
  private updateTimer: number = -1;
  private readonly attachments = new NativeChatAttachments();
  private readonly backup = new NativeChatBackup();
  private readonly accountController = new NativeDeepSeekAccountController();
  private authBrowser = new webview.WebviewController();
  private recordingTimer: number = -1;
  private readonly authorizationLoopback = new NativeOAuthLoopbackServer();
  private readonly balanceStore = new NativeBalanceStore();
  private balanceRequest?: NativeBalanceRequest;
  private balanceFetchedAt: number = 0;
  private balanceBinding: string = '';
  private balanceLocale: string = '';
  private balanceRateLimitedUntil: number = 0;
  private balanceRefreshTimer: number = -1;
  private balanceSettleTimer: number = -1;
  private balanceRefreshEnabled: boolean = true;
  @State private migrationInProgress: boolean = false;
  private migrationNavigationStarted: boolean = false;
  private migrationPageWasHidden: boolean = false;
  @State private reloadingMigratedHistory: boolean = false;
  @State private migrationReloadFailed: boolean = false;
  private migrationUsed: boolean = false;
  private coldMigrationChecked: boolean = false;
  @State private legacyWebMigrationPending: boolean = false;
  @StorageProp(NUWA_INCOMING_SHARE_SEQ_KEY) @Watch('handleIncomingShareSeq') private incomingShareSeq: number = 0;
  @StorageProp(NUWA_CONTINUATION_SEQ_KEY) @Watch('handleContinuationSeq') private continuationSeq: number = 0;
  @State private incomingChoice: NativeIncomingSharePayload | null = null;
  @State private composerHeight: number = 112;
  private readonly navPathStack: NavPathStack = new NavPathStack();
  private readonly drawerNavStack: NavPathStack = new NavPathStack();
  private readonly settingsNavStack: NavPathStack = new NavPathStack();
  @State private headerCapsuleModifier: ImmersiveGlassCapsuleModifier = new ImmersiveGlassCapsuleModifier(true);
  @State private glassControlModifier: ImmersiveGlassControlModifier = new ImmersiveGlassControlModifier();
  @State private composerElevatedModifier: ImmersiveComposerModifier = new ImmersiveComposerModifier(true);
  @State private surfaceModifier: ImmersiveSurfaceModifier = new ImmersiveSurfaceModifier();
  private readonly proximityShare = new NativeProximityShareCoordinator(this.backup, {
    getContext: (): common.UIAbilityContext => this.host(),
    getLocale: (): NativeLocale => this.settings.locale,
    getWindowId: (): number => AppStorage.get<number>(NUWA_MAIN_WINDOW_ID_KEY) ?? 0,
    prepareActiveSession: (): Promise<NativeConversation | null> => this.prepareActiveSessionForShare(),
    onSharedToast: (message: string): void => { this.toast(message); },
  });
  private readonly scroller = new Scroller();
  private readonly sidebarScroller = new ListScroller();
  private readonly sidebarSearch = new NativeSidebarSearch();
  private readonly searchIndex = new NativeSearchIndexStore();
  private sidebarSearchHits: Map<string, NativeSearchHit> = new Map<string, NativeSearchHit>();
  private searchQueryGen: number = 0;
  private searchBackfillTimer: number = -1;
  private searchBackfillRunning: boolean = false;
  private pendingJumpMessageId: string = '';
  @State private blinkingJumpMessageId: string = '';
  @State private blinkingJumpPhaseOn: boolean = false;
  private jumpBlinkTimer: number = -1;
  private customWindowStart: number = -1;
  private customWindowEnd: number = -1;
  private sidebarDrawerReady: boolean = false;
  private sidebarDrawerFirst?: VisibleListContentInfo;
  private sidebarDrawerPosition?: NativeSidebarScrollPosition;
  private sidebarSessions?: NativeConversation[];
  private sidebarGroups: NativeConversationGroup[] = [];
  private filteredSidebarGroups: NativeConversationGroup[] = [];
  private sidebarHistorySource?: NativeConversation[];
  private sidebarProjects: Map<string, NativeConversation[]> = new Map<string, NativeConversation[]>();
  private sidebarProjectChats: NativeConversation[] = [];
  private sidebarGroupGen: number = 0;
  private sidebarFilterGen: number = 0;
  @State private sidebarPreparing: boolean = false;
  @State private sidebarSearching: boolean = false;
  private sidebarQuery: string = '';
  private sidebarLimit: number = SIDEBAR_HISTORY_PAGE_SIZE;
  private sidebarResultCount: number = 0;
  private sidebarDateTimer: number = -1;
  private readonly messageList = new NativeMessageList();
  private readonly branchScrollAnchor = new NativeBranchScrollAnchor();
  private messagePath: NativeConversationMessage[] = [];
  private visibleSession?: NativeConversation;
  @State private expandedImageMessageIds: string[] = [];
  private cachedContextSession?: NativeConversation;
  private cachedContextPath?: NativeConversationMessage[];
  private cachedContextCompactions?: NativeCompactionSpan[];
  private cachedContextAutoCompact?: boolean;
  private cachedContextStats?: NativeContextStats;
  private cachedCompactionEndSession?: NativeConversation;
  private cachedCompactionEndSpans?: NativeCompactionSpan[];
  private cachedCompactionEndMap: Map<string, NativeCompactionSpan> = new Map();
  private messageRange: NativeMessageRange = { start: 0, end: 0 };
  private messageLimit: number = CHAT_PAGE_SIZE;
  private rangeFromTop: boolean = false;
  private firstVisibleRow: number = 0;
  private listViewportHeight: number = 0;
  @State private followLatest: boolean = true;
  private anchorTimer: number = -1;
  private readonly drafts: Map<string, NativeDraft> = new Map();
  private readonly studioStorage = new NativeCharacterStudioStorage();
  private studioWrites: Promise<void> = Promise.resolve();
  private openingStudioSession: boolean = false;
  @State private studioReadError: boolean = false;
  @State private studioSnapshot: CharacterStudioSnapshot = createEmptyStudioSnapshot();
  @State private characterStudioSheetVisible: boolean = false;
  @State private characterStudioInitialId: string = '';
  @State private characterStudioOpenNew: boolean = false;
  @State private projectStudioSheetVisible: boolean = false;
  @State private projectStudioGroupId: string = '';
  @State private expandedProjectIds: string[] = [];
  private studioActiveTurnPrefix: Map<string, string> = new Map();
  private readonly memoryExtractions = new Map<string, NativeMemoryExtraction>();
  @State private liveInvocations: CharacterInvocationRecord[] = [];
  @State private visible: boolean = false;
  private latestScrollGeneration: number = 0;
  private latestScrollQueued: boolean = false;
  private streamCheckpointTimer: number = -1;
  private rejectedImageBinding: string = '';
  private rejectedHistoryImageOrder: string[] = [];
  private rejectedHistoryImages: Set<string> = new Set();
  private rejectedImagesLoadedBinding: string = '';
  private streamFrame: number = -1;
  private drawerTouchDownAt: number = 0;
  private drawerPanStartedAt: number | undefined;
  private titleTap: number = 0;
  private readonly recognition = new HarmonySpeechRecognition((id: string, state: string, text?: string, code?: string) => {
    if (id !== this.recognitionId) {
      return;
    }
    if (state === 'started') {
      this.voiceInputPhase = 'recording';
      this.startRecordingClock();
    } else if (state === 'limit') {
      this.toast(this.label('已达到单次录音时长上限', 'Maximum recording length reached'));
    } else if (state === 'transcribing') {
      this.voiceInputPhase = 'transcribing';
      this.stopRecordingClock();
    } else if (state === 'done' || state === 'error' || state === 'cancelled') {
      const wasHoldMode = this.holdVoiceMode;
      this.voiceInputPhase = 'idle';
      this.holdVoiceMode = false;
      this.holdVoiceCanceling = false;
      this.stopRecordingClock();
      this.recognitionId = '';
      if (state === 'done') {
        const result = text?.trim() ?? '';
        if (result) {
          this.insertComposerText(result, this.composerSelection, !wasHoldMode);
          if (wasHoldMode && this.canSendDraft()) {
            this.getUIContext().animateTo({ curve: nativeSpringCurve(0.28, 0.82) }, () => {
              this.sendDraft();
            });
          }
        } else {
          this.toast(this.label('未识别到语音内容', 'No speech detected'));
        }
      } else if (state === 'error') {
        void recordNativeFeedbackLog(this.host(), 'warn', 'speech', 'Voice input unavailable', code);
        this.toast(this.speechError(code, true));
      }
    }
  }, (id: string, level: number) => {
    if (id === this.recognitionId && this.voiceInputPhase === 'recording' && (!this.wide() || this.holdVoiceMode)) {
      this.voiceLevel = level;
    }
  });
  private readonly speaker = new HarmonyTextToSpeech((id: string, state: string, code?: string) => {
    if (id !== this.readingId) return;
    if (state === 'playing') {
      this.readingState = 'playing';
      return;
    }
    this.readingId = '';
    this.readingState = 'idle';
    if (state === 'error' || state === 'unavailable') {
      void recordNativeFeedbackLog(this.host(), 'warn', 'speech', 'Read-aloud unavailable', code);
      this.toast(this.speechError(code, false));
    }
  });

  aboutToAppear(): void {
    this.balanceRefreshEnabled = true;
    this.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.RESIZE);
    this.unsubscribeLowMemory = onHarmonyLowMemory((): void => {
      clearNativeMarkdownBlockCache();
      clearNativeCodeHighlightCache();
      clearNativeTokenEstimateCache();
      this.cachedContextSession = undefined;
      this.cachedContextPath = undefined;
      this.cachedContextStats = undefined;
      this.cachedCompactionEndSession = undefined;
      this.cachedCompactionEndSpans = undefined;
      this.cachedCompactionEndMap.clear();
      this.trimConversationCache(0);
      if (this.messageLimit > CHAT_PAGE_SIZE && this.followLatest && this.laterCount === 0) {
        this.messageLimit = CHAT_PAGE_SIZE;
        this.updateMessageWindow(true);
      }
    });
    void this.load();
    registerNativePersistenceFlusher((): Promise<void> => this.flushPendingPersistence());
    void getNativeCurrentVersion().then((version: string) => { this.appVersion = version; }).catch(() => {});
    void this.startUpdateChecks();
  }

  onPageShow(): void {
    this.visible = true;
    this.releaseReplySuspendDelay();
    this.proximityShare.register();
    this.showPendingAuthorizationSuccess();
    this.refreshSidebarHistory();
    this.scheduleSidebarDateRefresh();
    if (this.replies.length) this.replies = Array.from(this.replies);
    if (this.loaded) {
      this.syncContinuationState();
      void this.consumeContinuation();
      void this.consumeIncomingShares();
      void this.refreshBalance();
      void this.syncRankChordOnActive();
    }
    if (this.updateTimer >= 0) {
      void this.resumeUpdateChecks();
    }
    if (this.migrationInProgress) {
      if (this.migrationPageWasHidden) void this.reloadMigratedHistory();
    } else {
      this.retryHistorySave();
      this.trimConversationCache();
    }
  }

  private async reloadMigratedHistory(): Promise<void> {
    if (this.reloadingMigratedHistory) return;
    this.reloadingMigratedHistory = true;
    let reloaded = false;
    try {
      const history = await this.storage.loadConversations(this.host());
      if (history.activeId !== this.history.activeId) {
        this.rememberCurrentDraft();
        this.stopVoice();
        this.closeMessageEditor();
        this.history = history;
        this.restoreDraft(history.activeId ?? '');
      } else {
        this.history = history;
      }
      this.conversationCache.confirm(this.history.sessions);
      await this.reconcileStudioLinks();
      reloaded = true;
    } catch {
      this.cancelHistorySaveRetry();
      this.migrationReloadFailed = true;
      this.toast(this.label('无法读取导入的对话', "Unable to load imported chats"));
    } finally {
      this.reloadingMigratedHistory = false;
      if (reloaded) {
        this.migrationReloadFailed = false;
        this.migrationPageWasHidden = false;
        this.migrationNavigationStarted = false;
        this.migrationInProgress = false;
        this.restoreAuthorizationSettings();
        this.retryHistorySave();
        this.trimConversationCache();
      }
    }
  }

  onPageHide(): void {
    this.proximityShare.unregister();
    if (this.migrationNavigationStarted && !this.migrationPageWasHidden) {
      this.migrationPageWasHidden = true;
      this.cancelAllReplies();
    }
    this.branchScrollAnchor.cancel();
    this.dismissComposerTooltip();
    this.fileDropHint = null;
    this.clearUploadQuota();
    this.sidebarSearch.cancel();
    this.searchQueryGen++;
    this.sidebarFilterGen++;
    this.sidebarGroupGen++;
    this.sidebarPreparing = false;
    this.sidebarSearching = false;
    if (this.searchBackfillTimer >= 0) {
      clearTimeout(this.searchBackfillTimer);
      this.searchBackfillTimer = -1;
    }
    if (this.jumpBlinkTimer >= 0) {
      clearTimeout(this.jumpBlinkTimer);
      this.jumpBlinkTimer = -1;
    }
    this.visible = false;
    if (this.replies.length > 0) {
      this.acquireReplySuspendDelay();
    }
    clearTimeout(this.sidebarDateTimer);
    this.sidebarDateTimer = -1;
    this.cancelHistorySaveRetry();
    const needsHistoryFlush = this.replies.length > 0 || this.hasPendingHistorySave() || this.historyWritesPending > 0;
    if (needsHistoryFlush && !this.backupBusy && !this.migrationInProgress) {
      this.cancelStreamCheckpoint();
    }
    if (this.draftSaveTimer >= 0) {
      clearTimeout(this.draftSaveTimer);
      this.draftSaveTimer = -1;
    }
    if ((needsHistoryFlush || this.draftDirty) && this.loaded) {
      this.acquirePersistSuspendDelay();
      void this.flushPendingPersistence().finally((): void => {
        if (!this.replies.length) {
          this.releaseReplySuspendDelay();
        }
      });
    }
    if (this.streamFrame >= 0) {
      clearTimeout(this.streamFrame);
      this.streamFrame = -1;
    }
    this.cancelLatestScroll();
    this.cancelSmoothScroll();
    this.cancelPushUpTransition(false);
    if (this.holdVoiceMode || this.holdBarPressing || this.holdTouchTriggered) {
      this.holdBarPressing = false;
      this.stopVoice();
    }
    if (this.anchorTimer >= 0) {
      clearTimeout(this.anchorTimer);
      this.anchorTimer = -1;
    }
  }

  aboutToDisappear(): void {
    this.unsubscribeLowMemory?.();
    this.unsubscribeLowMemory = undefined;
    this.closeInlineCamera(true);
    this.onPageHide();
    this.closeDeleteNotice();
    this.closeUpdateNotice(false);
    this.closeMigrationChoice();
    this.balanceRefreshEnabled = false;
    this.resetBalance();
    this.cancelAllReplies();
    const shouldHoldForFlush = this.historyWritesPending > 0 || this.draftDirty || this.hasPendingHistorySave();
    if (shouldHoldForFlush) {
      void this.flushPendingPersistence().finally((): void => {
        this.releaseReplySuspendDelay();
      });
    } else {
      this.releaseReplySuspendDelay();
    }
    registerNativePersistenceFlusher(null);
    this.setReplyScreenKeepOn(false);
    this.stopVoice();
    this.speaker.destroy();
    this.closeAuthorization();
    this.authorizationReturnToAccount = false;
    this.authorizationSuccessPending = false;
    if (this.updateTimer >= 0) {
      clearInterval(this.updateTimer);
      this.updateTimer = -1;
    }
  }

  onBackPress(): boolean {
    if (this.signingOut) return true;
    if (this.chatLinkUrl) {
      this.backFromChatLink();
      return true;
    }
    if (this.deleteNotice) {
      if (!this.deleteNotice.busy) this.closeDeleteNotice();
    } else if (this.updateNotice) {
      this.closeUpdateNotice(true);
    } else if (this.imagePreview) {
      this.closeImagePreview();
    } else if (this.authorizing) {
      this.cancelAuthorization();
    } else if (this.rcProfileVisible) {
      if (!this.rcProfileSaving) this.rcProfileVisible = false;
    } else if (this.rcLoginVisible) {
      this.rcLoginVisible = false;
    } else if (this.sourcePanelEntry) {
      this.closeSources();
    } else if (this.shareImportVisible) {
      this.closeShareImport();
    } else if (this.incomingChoice) {
      this.incomingChoice = null;
    } else if (this.migrationChoice) {
      this.closeMigrationChoice();
    } else if (this.migrationPromptVisible) {
      if (!this.backupBusy) this.dismissMigrationPrompt();
    } else if (this.billingSheetVisible) {
      this.billingSheetVisible = false;
      this.billingSheetEstimate = null;
    } else if (this.contextSheetVisible) {
      this.contextSheetVisible = false;
    } else if (this.settingsVisible) {
      if (this.settingsSection === 'root') this.closeSettings();
      else this.returnToSettings();
    } else if (this.renamingId) {
      this.cancelSidebarRename(this.renamingId);
      this.trimConversationCache();
    } else if (this.selecting) {
      this.resetSelection();
    } else if (this.drawerOpen) {
      this.setDrawer(false);
    } else if (this.inlineCameraOpen) {
      this.closeInlineCamera(true);
    } else if (this.editId) {
      this.closeMessageEditor();
    } else if (!this.authenticated() && this.onboardingView !== 'home') {
      this.onboardingView = 'home';
    } else {
      return false;
    }
    return true;
  }

  private host(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private toast(message: string): void {
    this.clearUploadQuota();
    this.getUIContext().getPromptAction().showToast({ message });
  }

  private showUploadQuota(quota: NativeAttachmentQuota): void {
    this.clearUploadQuota();
    this.uploadQuotaText = quota.kind === 'count' ?
      this.label(`已上传文件数达到上限（${quota.limit} 个），可 `, `Uploaded file limit reached (${quota.limit} files). `) :
      this.label(`已上传文件占用空间达到上限（${quota.limit}GB），可 `,
        `Uploaded file storage limit reached (${quota.limit} GB). `);
    this.uploadQuotaTimer = setTimeout(() => { this.clearUploadQuota(); }, 5000);
  }

  private clearUploadQuota(): void {
    if (this.uploadQuotaTimer >= 0) {
      clearTimeout(this.uploadQuotaTimer);
      this.uploadQuotaTimer = -1;
    }
    if (this.uploadQuotaText) this.uploadQuotaText = '';
  }

  private async load(): Promise<void> {
    this.status = '';
    try {
      const context = this.host();
      // Start a fresh chat on cold launch. Drafts are restored by session when opened.
      this.history = selectConversation(await this.storage.loadConversations(context, true), null);
      await this.loadStudio(context);
      this.refreshSidebarHistory();
      this.conversationCache.confirm(this.history.sessions);
      let legacyFreeUpgrade = false;
      try {
        this.settings = await this.settingsStore.load(context);
        this.settingsLoadedCleanly = true;
        if (this.updateNotice) this.presentUpdate(this.updateNotice.update);
        if (this.settings.signedOut) {
          this.account = null;
          this.rcSession = null;
          void this.balanceStore.clear(context);
          await saveNativeAccount(null).catch(() => {});
          await saveNativeRankChordSession(context, null).catch(() => {});
        } else {
          this.account = await loadNativeAccount();
          this.rcSession = await loadNativeRankChordSession(context);
        }
        if (!this.settings.signedOut && this.settings.authMode === 'rankai-free' && !this.isRankChordSignedIn()) {
          legacyFreeUpgrade = true;
          this.settings.authMode = this.account ? 'deepseek-account' : 'api-key';
        }
        if (this.account && !this.settings.apiKey && !this.isUsingRankAIFree() &&
          !allowsKeylessNativeApi(this.settings.baseUrl, this.settings.protocol)) {
          this.settings.authMode = 'deepseek-account';
        }
        void this.refreshBalance();
        void this.syncRankChordOnActive();
      } catch {
        this.toast(this.label('无法读取已保存的服务设置', 'Unable to load the saved API configuration'));
      }
      await this.loadDrafts(context);
      void this.attachments.pruneStaleTemps(context).catch(() => {});
      await this.loadMigrationUsed(context);
      this.loaded = true;
      this.scheduleSearchIndexBackfill();
      if (legacyFreeUpgrade) {
        void this.promptLegacyRankAIFreeUpgrade();
      }
      this.trimConversationCache();
      this.applyTheme();
      this.refreshVisualModifiers();
      setNativeHapticEnabled(this.settings.hapticFeedback);
      await this.loadRejectedHistoryImages(context, this.settings.attachmentBinding);
      this.scrollToLatest();
      this.syncContinuationState();
      void this.consumeContinuation();
      void this.consumeIncomingShares();
      try {
        if (!await nativeLegacyWebMigrationDone(context)) {
          this.legacyWebMigrationPending = true;
        }
      } catch {
        // Retry legacy WebView upgrade detection on the next launch.
      }
      if (!this.coldMigrationChecked) {
        this.coldMigrationChecked = true;
        if (hasPendingNativeMigration(context)) void this.openHistoryMigration();
      }
    } catch {
      this.status = this.label('无法读取本地会话', "Unable to load local chats");
    }
  }

  private async save(context: common.UIAbilityContext = this.host(), checkpoint: boolean = false): Promise<void> {
    if (!this.loaded || this.deletingSessions || this.committingHistoryImport || this.migrationNavigationStarted) return;
    const sequence = ++this.historySaveSequence;
    this.historyWritesPending++;
    let full = !checkpoint || this.hasPendingHistorySave();
    try {
      let snapshot = this.historyWithPartialReplies();
      if (!full) {
        const dirty = this.replies.map<string>((reply: NativeReply): string => reply.sessionId);
        try {
          await this.storage.saveConversations(context, snapshot, dirty);
          this.conversationCache.confirm(snapshot.sessions, new Set<string>(dirty));
        } catch (error) {
          if (this.deletingSessions) return;
          // Retry with the current history after the import replaces its snapshot.
          if (this.committingHistoryImport || this.migrationNavigationStarted) throw error as Error;
          full = true;
          snapshot = this.historyWithPartialReplies();
          await this.storage.saveConversations(context, snapshot);
        }
      } else {
        await this.storage.saveConversations(context, snapshot);
      }
      if (full) {
        this.conversationCache.confirm(snapshot.sessions);
        this.historyFullSaveSequence = Math.max(sequence, this.historyFullSaveSequence);
        const activeReplyIds = new Set<string>(this.replies.map((r: NativeReply): string => r.sessionId));
        for (const s of snapshot.sessions) {
          if (!s.unloaded && !s.unreadable && !activeReplyIds.has(s.id)) {
            void this.searchIndex.indexSessionIncremental(context, s, this.storage.committedDigest(s));
          }
        }
        if (!this.hasPendingHistorySave()) {
          this.historySaveError = false;
          this.historySaveRetryAttempt = 0;
          this.cancelHistorySaveRetry();
        }
      }
      this.acknowledgeSentDrafts(snapshot);
    } catch {
      if (sequence > this.historyFullSaveSequence) {
        this.historyFailedSaveSequence = Math.max(this.historyFailedSaveSequence, sequence);
        this.scheduleHistorySaveRetry();
      }
    } finally {
      this.historyWritesPending--;
      this.trimConversationCache();
    }
  }

  private async adoptHistoryImport(merged: NativeBackupMergeResult): Promise<void> {
    this.history = merged.history;
    await this.reconcileStudioLinks();
    if (merged.pendingSync) {
      this.historyFailedSaveSequence = ++this.historySaveSequence;
      this.historySaveError = true;
      this.scheduleHistorySaveRetry();
      throw new NativeHistoryPublishedError(this.label('对话已导入，写盘待确认。请保留备份并重试。',
        'Chats imported. Keep the backup and retry to confirm the save.'));
    }
    this.conversationCache.confirm(this.history.sessions);
  }

  private hasPendingHistorySave(): boolean {
    return this.historyFailedSaveSequence > this.historyFullSaveSequence;
  }

  private cancelHistorySaveRetry(): void {
    if (this.historySaveRetryTimer >= 0) {
      clearTimeout(this.historySaveRetryTimer);
      this.historySaveRetryTimer = -1;
    }
  }

  private scheduleHistorySaveRetry(): void {
    if (this.historySaveRetryAttempt >= HISTORY_SAVE_RETRY_DELAYS.length) {
      this.historySaveError = true;
      return;
    }
    if (!this.visible || this.historySaveRetryTimer >= 0) return;
    this.historySaveRetryTimer = setTimeout(() => {
      this.historySaveRetryTimer = -1;
      if (!this.hasPendingHistorySave()) return;
      if (this.backupBusy || this.migrationInProgress || this.signingOut) {
        this.scheduleHistorySaveRetry();
        return;
      }
      this.historySaveRetryAttempt++;
      void this.save();
    }, HISTORY_SAVE_RETRY_DELAYS[this.historySaveRetryAttempt]);
  }

  private retryHistorySave(): void {
    if (this.migrationReloadFailed) {
      void this.reloadMigratedHistory();
      return;
    }
    if (!this.loaded || !this.hasPendingHistorySave()) return;
    if (this.backupBusy || this.migrationInProgress || this.signingOut) {
      this.scheduleHistorySaveRetry();
      return;
    }
    this.cancelHistorySaveRetry();
    this.historySaveRetryAttempt = 0;
    void this.save();
  }

  private paintLiveReplies(): void {
    if (!this.visible || this.streamFrame >= 0) return;
    // NativeMarkdown & NativeLiveThoughtParagraphs run their own smooth DisplaySync character pacers;
    // pushing live chunks at 32ms (64ms on low-perf) minimizes root NativeChat rebuilds with zero visual stutter.
    const interval = isHarmonyLowPerfDevice() ? 64 : (getEffectiveHarmonyVisualTier() === 'smooth' ? 48 : 32);
    this.streamFrame = setTimeout(() => {
      this.streamFrame = -1;
      this.replies = Array.from(this.replies);
      if (this.reply() && this.followLatest && this.laterCount === 0) this.scrollToLatest();
    }, interval);
  }

  private async flushPendingPersistence(): Promise<void> {
    if (!this.loaded) return;
    const context = this.host();
    const tasks: Promise<void>[] = [];
    if ((this.replies.length > 0 || this.hasPendingHistorySave()) && !this.backupBusy && !this.migrationInProgress) {
      this.cancelStreamCheckpoint();
      tasks.push(this.save(context, false));
    }
    if (this.draftSaveTimer >= 0) {
      clearTimeout(this.draftSaveTimer);
      this.draftSaveTimer = -1;
    }
    if (this.draftDirty && this.draftStorageReady) {
      tasks.push(this.persistDrafts());
    }
    tasks.push(this.studioWrites.then((): Promise<void> => this.studioStorage.flush()));
    tasks.push(flushNativeChatStorage());
    await Promise.allSettled(tasks);
  }

  private scheduleStreamCheckpoint(context: common.UIAbilityContext): void {
    if (this.deletingSessions || this.streamCheckpointTimer >= 0) return;
    if (this.streamCheckpointInFlight) {
      this.streamCheckpointPending = true;
      return;
    }
    this.streamCheckpointTimer = setTimeout(() => {
      this.streamCheckpointTimer = -1;
      if (!this.replies.length) return;
      this.streamCheckpointInFlight = true;
      this.streamCheckpointPending = false;
      void this.save(context, true).finally((): void => {
        this.streamCheckpointInFlight = false;
        if (this.streamCheckpointPending && this.replies.length > 0 && !this.deletingSessions) {
          this.streamCheckpointPending = false;
          this.scheduleStreamCheckpoint(context);
        }
      });
    }, STREAM_CHECKPOINT_MS);
  }

  private cancelStreamCheckpoint(): void {
    if (this.streamCheckpointTimer >= 0) {
      clearTimeout(this.streamCheckpointTimer);
      this.streamCheckpointTimer = -1;
    }
  }

  private acknowledgeSentDrafts(snapshot: NativeConversationState): void {
    if (!this.draftHistoryWrites.size) return;
    this.draftHistoryWrites.forEach((sessionId: string, replyId: string): void => {
      const session = snapshot.sessions.find((item: NativeConversation): boolean => item.id === sessionId);
      if (session?.messages.some((message: NativeConversationMessage): boolean => message.id === replyId)) {
        this.draftHistoryWrites.delete(replyId);
      }
    });
    if (!this.draftHistoryWrites.size && this.draftDirty) void this.persistDrafts();
  }

  private settingsSnapshot(): NativeSettings {
    return {
      baseUrl: this.settings.baseUrl, apiKey: this.settings.apiKey, model: this.settings.model,
      protocol: this.settings.protocol, credentialDraft: this.settings.credentialDraft,
      thinking: this.settings.thinking, search: this.settings.search,
      autoCompactEnabled: this.settings.autoCompactEnabled,
      ttsMuted: this.settings.ttsMuted, authMode: this.settings.authMode,
      signedOut: this.settings.signedOut,
      speechEngine: this.settings.speechEngine, speechVoice: this.settings.speechVoice,
      hapticFeedback: this.settings.hapticFeedback,
      alwaysExpandThinking: this.settings.alwaysExpandThinking,
      pullUpNewChat: this.settings.pullUpNewChat,
      migrationPromptHandled: this.settings.migrationPromptHandled,
      desktopSidebarCollapsed: this.settings.desktopSidebarCollapsed,
      theme: this.settings.theme, visualEffectMode: this.settings.visualEffectMode,
      chatFontSize: this.settings.chatFontSize,
      followSystemFontSize: this.settings.followSystemFontSize,
      attachmentBinding: this.settings.attachmentBinding,
      locale: this.settings.locale, location: this.settings.location,
    };
  }

  private label(chinese: string, english: string): string {
    return this.settings.locale === 'en-US' ? english : chinese;
  }

  private historyGroupLabel(key: string, label: string): string {
    if (this.settings.locale === 'en-US') {
      switch (key) {
        case 'pinned': return 'Pinned';
        case 'today': return 'Today';
        case 'yesterday': return 'Yesterday';
        case 'week': return '7 Days';
        case 'month': return '30 Days';
      }
    }
    return label;
  }

  private async promptLegacyRankAIFreeUpgrade(): Promise<void> {
    if (this.isRankChordSignedIn()) {
      return;
    }
    const selected = await this.getUIContext().getPromptAction().showDialog({
      title: this.label('免费通道已升级', 'Free Access Upgraded'),
      message: this.label(
        '免费通道现已支持 联网搜索 和 文档上传，请登录 RankChord 账号继续免费体验吧',
        'Free access now supports Web Search and Document Upload. Sign in to your RankChord Account to continue enjoying it for free.'
      ),
      buttons: [
        { text: this.label('稍后再说', 'Later'), color: '#61666B' },
        { text: this.label('登录 RankChord 账号', 'Sign in to RankChord Account'), color: '#2563EB' },
      ],
    }).catch(() => undefined);
    if (!this.isRankChordSignedIn() && this.settings.authMode !== 'rankai-free') {
      void this.saveSettings();
    }
    if (selected?.index === 1) {
      if (this.authenticated()) {
        this.rcLoginVisible = true;
      } else {
        this.onboardingView = 'rankchord-account';
      }
    }
  }

  private async saveSettings(manualPreference?: 'locale' | 'location'): Promise<void> {
    if (!this.settingsLoadedCleanly && !this.settings.apiKey && !this.settings.signedOut) {
      return;
    }
    try {
      await this.settingsStore.save(this.host(), this.settingsSnapshot(), manualPreference);
      this.settingsLoadedCleanly = true;
    } catch {
      this.toast(this.label('无法保存设置', "Unable to save settings"));
    }
  }

  private refreshVisualModifiers(): void {
    setHarmonyVisualEffectMode(this.settings.visualEffectMode);
    this.headerCapsuleModifier = new ImmersiveGlassCapsuleModifier(true);
    this.glassControlModifier = new ImmersiveGlassControlModifier();
    this.composerElevatedModifier = new ImmersiveComposerModifier(true);
    this.surfaceModifier = new ImmersiveSurfaceModifier();
    this.visualTierRevision += 1;
  }

  private setVisualEffectMode(mode: NativeVisualEffectMode): void {
    if (this.settings.visualEffectMode === mode) return;
    this.settings.visualEffectMode = mode;
    this.refreshVisualModifiers();
    void this.saveSettings();
  }

  private isDarkEffective(): boolean {
    if (this.settings.theme === 'dark') return true;
    if (this.settings.theme === 'light') return false;
    try {
      return this.host().config?.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    } catch {
      return false;
    }
  }

  private applyTheme(): void {
    const mode = this.settings.theme === 'dark' ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK :
      this.settings.theme === 'light' ? ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT :
        ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET;
    try {
      this.host().getApplicationContext().setColorMode(mode);
      this.refreshVisualModifiers();
    } catch {
      this.toast(this.label('无法应用外观设置', "Unable to apply theme"));
    }
  }

  private accountToken(): string {
    return !this.settings.signedOut && this.settings.authMode === 'deepseek-account' ? this.account?.token ?? '' : '';
  }

  private isRankChordSignedIn(): boolean {
    return this.rcSession !== null && !!this.rcSession.user.id &&
      (!!this.rcSession.refreshToken || !!this.rcSession.accessToken);
  }

  private hasPersonalRankAIKey(): boolean {
    return this.isRankChordSignedIn() && !!(this.rcSession?.rankaiApiKey.trim());
  }

  /** 赠金/余额数字展示严格由服务端 app_daily_quota_mode 控制；限时免费期（unlimited）对外隐藏 */
  private shouldShowRankAIGiftUi(): boolean {
    const mode = this.rcSession?.dailyQuotaMode ?? 'unlimited';
    return this.hasPersonalRankAIKey() &&
      (mode === 'daily_grant' || mode === 'strict_billing' || mode === 'daily_random');
  }

  private activeRankAISecret(): string {
    const personal = this.rcSession?.rankaiApiKey.trim() ?? '';
    return personal || RANKAI_API_KEY;
  }

  private isUsingRankAIFree(): boolean {
    return !this.settings.signedOut && this.settings.authMode === 'rankai-free' && this.isRankChordSignedIn();
  }

  private visibleBalance(): NativeDeepSeekBalance | null {
    if (this.isUsingRankAIFree() && !this.shouldShowRankAIGiftUi()) {
      return null;
    }
    return this.balance;
  }

  private visibleBalanceFormatted(): string {
    const bal = this.visibleBalance();
    return bal ? bal.formatted : '';
  }

  private soonestExpiringGiftHint(): string {
    if (!this.shouldShowRankAIGiftUi() || !this.isUsingRankAIFree() || !this.balance?.grantedLots) {
      return '';
    }
    const lots = this.balance.grantedLots;
    for (let i = 0; i < lots.length; i++) {
      const lot: NativeGrantedCreditLot = lots[i];
      if (lot.expiresAt && Number(lot.remainingBalance) > 0) {
        const timeStr = formatRankChordLotExpiry(lot.expiresAt, this.settings.locale);
        if (!timeStr) continue;
        return this.label(
          `¥${lot.remainingBalance} 将于 ${timeStr} 过期，调用时优先消耗`,
          `¥${lot.remainingBalance} expires ${timeStr} (used first)`
        );
      }
    }
    return '';
  }

  private rankChordAvatarSource(): ResourceStr {
    const url = this.rcSession?.user.avatarUrl?.trim() ?? '';
    return url.length > 0 ? url : $r('app.media.native_welcome_logo');
  }

  private authenticated(): boolean {
    return !this.settings.signedOut && (!!this.settings.apiKey || !!this.accountToken() || this.isUsingRankAIFree() ||
      (!!this.settings.model.trim() && allowsKeylessNativeApi(this.settings.baseUrl, this.settings.protocol)));
  }

  private resetBalance(clearCached: boolean = false): void {
    clearTimeout(this.balanceRefreshTimer);
    this.balanceRefreshTimer = -1;
    clearTimeout(this.balanceSettleTimer);
    this.balanceSettleTimer = -1;
    this.balanceRequest?.cancel();
    this.balanceRequest = undefined;
    this.balance = null;
    this.balanceFetchedAt = 0;
    this.balanceRateLimitedUntil = 0;
    if (clearCached) {
      this.balanceBinding = '';
      void this.balanceStore.clear(this.host());
    }
  }

  private async refreshBalance(force: boolean = false): Promise<void> {
    if (!this.balanceRefreshEnabled || this.signingOut) return;
    const usingRankAI = this.isUsingRankAIFree();
    if (usingRankAI && !this.hasPersonalRankAIKey()) {
      this.resetBalance();
      return;
    }
    const token = usingRankAI ? '' : this.accountToken();
    if (!usingRankAI && !token && this.settings.protocol === 'gemini') {
      this.resetBalance();
      return;
    }
    const key = usingRankAI ? (this.rcSession?.rankaiApiKey.trim() ?? '') :
      (this.settings.signedOut ? '' : this.settings.apiKey.trim());
    const baseUrl = usingRankAI ? RANKAI_BASE_URL : this.settings.baseUrl;
    const binding = this.settings.attachmentBinding;
    const locale = this.settings.locale;
    if (binding !== this.balanceBinding) {
      const previousBinding = this.balanceBinding;
      this.resetBalance();
      this.balanceBinding = binding;
      this.balanceLocale = locale;
      if (previousBinding) void this.balanceStore.clear(this.host(), previousBinding);
    } else if (locale !== this.balanceLocale) {
      this.balanceRequest?.cancel();
      this.balanceRequest = undefined;
      this.balance = null;
      this.balanceFetchedAt = 0;
      this.balanceLocale = locale;
    }
    if (!token && !key) return;
    const now = Date.now();
    if (this.balance && now < this.balanceRateLimitedUntil) return;
    if (!force && (this.balanceRequest || (this.balance && now - this.balanceFetchedAt < 15000))) return;
    this.balanceRequest?.cancel();
    const request = new NativeBalanceRequest();
    this.balanceRequest = request;
    const context = this.host();
    const isCurrent = (): boolean => this.balanceRequest === request && this.settings.attachmentBinding === binding &&
      this.settings.locale === locale && !this.settings.signedOut && !this.signingOut;
    try {
      if (!this.balance) {
        const cached = await this.balanceStore.load(context, binding, locale);
        if (!isCurrent()) return;
        if (cached) this.balance = cached;
      }
      if (Date.now() < this.balanceRateLimitedUntil) return;
      const balance = await request.fetch(baseUrl, key, token, locale);
      if (!isCurrent()) return;
      if (request.retryAfterMs) this.balanceRateLimitedUntil = Date.now() + request.retryAfterMs;
      if (balance) {
        this.balance = balance;
        this.balanceFetchedAt = Date.now();
        void this.balanceStore.save(context, binding, locale, balance);
        if (usingRankAI && balance.dailyQuotaMode && this.rcSession &&
          this.rcSession.dailyQuotaMode !== balance.dailyQuotaMode) {
          const updated: NativeRankChordSession = {
            accessToken: this.rcSession.accessToken,
            refreshToken: this.rcSession.refreshToken,
            accessExpiresAt: this.rcSession.accessExpiresAt,
            sessionId: this.rcSession.sessionId,
            user: this.rcSession.user,
            rankaiApiKey: this.rcSession.rankaiApiKey,
            rankaiKeyId: this.rcSession.rankaiKeyId,
            dailyQuotaMode: balance.dailyQuotaMode,
          };
          this.rcSession = updated;
          void saveNativeRankChordSession(context, updated).catch(() => {});
        }
      }
    } finally {
      if (this.balanceRequest === request) this.balanceRequest = undefined;
    }
  }

  private queueBalanceRefresh(binding: string): void {
    if (!this.balanceRefreshEnabled || this.signingOut || this.settings.signedOut ||
      this.settings.attachmentBinding !== binding) return;
    clearTimeout(this.balanceRefreshTimer);
    clearTimeout(this.balanceSettleTimer);
    void this.refreshBalance(true);
    this.balanceRefreshTimer = setTimeout(() => {
      this.balanceRefreshTimer = -1;
      if (this.settings.attachmentBinding === binding) void this.refreshBalance(true);
    }, 2500);
    // DeepSeek 官方余额常有 5~15 秒延迟入账，二次补刷避免下次打开 App 余额突降
    this.balanceSettleTimer = setTimeout(() => {
      this.balanceSettleTimer = -1;
      if (this.settings.attachmentBinding === binding) void this.refreshBalance(true);
    }, 12000);
  }

  private async connectKey(credential: NativeApiCredential): Promise<void> {
    if (this.signingOut) throw new Error(this.label('正在退出登录，请稍候', 'Signing out. Please wait.'));
    const settings = this.settingsSnapshot();
    settings.apiKey = credential.apiKey;
    settings.baseUrl = credential.baseUrl;
    settings.model = credential.model;
    settings.protocol = credential.protocol;
    settings.authMode = 'api-key';
    settings.signedOut = false;
    settings.attachmentBinding = util.generateRandomUUID(true);
    await this.settingsStore.save(this.host(), settings, undefined, true);
    settings.credentialDraft = null;
    this.settings = settings;
    this.onboardingView = 'home';
    if (settings.apiKey) {
      this.offerMigrationPrompt();
    }
    void this.refreshBalance();
  }

  private prepareCredentialSettings(): void {
    this.settingsKey = '';
    this.settingsKeyEditing = false;
    const draft = this.settings.credentialDraft;
    this.settingsBase = draft?.baseUrl ?? this.settings.baseUrl;
    this.settingsModel = draft?.model ?? this.settings.model;
    this.settingsProtocol = draft?.protocol ?? this.settings.protocol;
    this.settingsError = '';
  }

  private settingsEndpointMatches(): boolean {
    return this.settingsBase.trim() === this.settings.baseUrl.trim() && this.settingsProtocol === this.settings.protocol;
  }

  private commitSettingsModel(): void {
    const model = this.settingsModel.trim();
    if (this.settingsVerifying || !model || !this.settingsEndpointMatches() || model === this.settings.model) return;
    this.settings.model = model;
    void this.saveSettings();
  }

  private finishCredentialSettings(): void {
    if (!this.settingsVerifying) this.commitCredentialFields();
    this.settingsKey = '';
    this.settingsKeyEditing = false;
    this.settingsError = '';
  }

  private commitCredentialFields(): void {
    const baseUrl = this.settingsBase.trim();
    const model = this.settingsModel.trim();
    const activeDraft = this.settings.credentialDraft;
    if (!this.settingsEndpointMatches()) {
      const credentialDraft: NativeApiCredentialDraft = { baseUrl, model, protocol: this.settingsProtocol };
      this.settings.credentialDraft = credentialDraft;
      void this.settingsStore.saveCredentialDraft(this.host(), credentialDraft).catch(() => {
        this.toast(this.label('无法保存待验证的接口设置', 'Unable to save pending endpoint settings'));
      });
    } else {
      this.commitSettingsModel();
      if (activeDraft) {
        this.settings.credentialDraft = null;
        void this.settingsStore.saveCredentialDraft(this.host(), null).catch(() => {
          this.toast(this.label('无法清除待验证的接口设置', 'Unable to clear pending endpoint settings'));
        });
      }
    }
  }

  private editSettingsKey(): void {
    this.settingsKeyEditing = true;
    setTimeout(() => {
      if (this.settingsVisible && this.settingsSection === 'account' && this.settingsKeyEditing) {
        this.getUIContext().getFocusController().requestFocus('nuwa-account-api-key');
      }
    }, 0);
  }

  private finishSettingsKeyEdit(): void {
    if (this.settings.apiKey && !this.settingsKey.trim() && this.settingsEndpointMatches()) {
      this.settingsKey = '';
      this.settingsKeyEditing = false;
      this.settingsError = '';
    }
  }

  private async verifySettingsKey(): Promise<void> {
    if (this.settingsVerifying || !this.canVerifySettings()) {
      return;
    }
    const credential: NativeApiCredential = {
      apiKey: this.settingsKey.trim(), baseUrl: this.settingsBase.trim(),
      model: this.settingsModel.trim(), protocol: this.settingsProtocol,
    };
    this.commitCredentialFields();
    this.settingsVerifying = true;
    this.settingsError = '';
    try {
      await verifyNativeApiCredential(credential);
      await this.connectKey(credential);
      this.prepareCredentialSettings();
    } catch (error) {
      this.settingsError = nativeCredentialError(error as Error, this.settings.locale);
    } finally {
      this.settingsVerifying = false;
    }
  }

  private canVerifySettings(): boolean {
    return !!this.settingsBase.trim() && !!this.settingsModel.trim() &&
      (!!this.settingsKey.trim() || allowsKeylessNativeApi(this.settingsBase, this.settingsProtocol));
  }

  private async startAuthorization(inBrowser: boolean = false): Promise<void> {
    if (this.authorizing || this.signingOut || this.backupBusy || this.settingsVerifying) {
      return;
    }
    this.authorizationReturnToAccount = this.settingsVisible && this.settingsSection === 'account';
    this.authorizing = true;
    if (this.authorizationReturnToAccount) this.settingsVisible = false;
    await this.loadAuthorization(inBrowser);
  }

  private async loadAuthorization(inBrowser: boolean, refreshing: boolean = false): Promise<void> {
    this.authorizationUrl = '';
    this.authorizationInBrowser = inBrowser;
    this.authorizationRetry = false;
    this.authorizationStatus = refreshing ?
      this.label('换取账号令牌失败，正在刷新授权页面…', 'Could not get an account token. Reloading the sign-in page…') :
      this.label('正在连接 DeepSeek 开放平台…', 'Connecting to DeepSeek Platform…');
    const attempt = ++this.authAttempt;
    try {
      const callback = inBrowser ? await this.authorizationLoopback.start(
        (target: string): boolean => this.handleAuthorizationCallback(target, attempt),
        (reason: 'timeout' | 'unavailable'): void => {
          if (attempt !== this.authAttempt) return;
          this.offerAuthorizationRetry(reason === 'timeout' ? this.label('授权已超时，请重试', 'Authorization timed out. Please try again.') :
            this.label('浏览器授权连接中断，请重试', 'Connection to browser sign-in was lost. Please try again.'));
        }) : undefined;
      if (attempt !== this.authAttempt) return;
      const challenge = await this.accountController.startLogin(this.host(),
        this.settings.locale === 'en-US' ? 'en_US' : 'zh_CN', callback);
      if (attempt !== this.authAttempt) return;
      if (inBrowser) {
        this.authorizationStatus = this.label('请在系统浏览器完成授权后返回 Nuwa', 'Finish authorizing in your browser, then return to Nuwa.');
        await this.host().openLink(challenge.authorizeUrl, { appLinkingOnly: false });
      } else {
        this.authorizationStatus = this.label('请登录并授权 Nuwa 使用你的 DeepSeek API 账号', "Sign in to authorize Nuwa to use your DeepSeek API account");
        this.authBrowser = new webview.WebviewController();
        this.authorizationUrl = challenge.authorizeUrl;
      }
    } catch (error) {
      if (attempt === this.authAttempt) {
        this.offerAuthorizationRetry(this.label('连接开放平台失败，请检查网络后重试',
          'Could not connect to DeepSeek Platform. Check your connection and try again.'));
        this.toast((error as Error).message || this.label('无法连接 DeepSeek 开放平台', 'Unable to connect to DeepSeek Platform'));
      }
    }
  }

  private switchAuthorizationToBrowser(): void {
    if (!this.authorizationUrl || this.authorizationInBrowser || this.storingAccount) return;
    this.resetAuthorizationAttempt();
    void this.loadAuthorization(true);
  }

  private cancelAuthorization(): void {
    if (this.storingAccount) return;
    this.closeAuthorization();
    this.restoreAuthorizationSettings();
  }

  private closeAuthorization(): void {
    this.resetAuthorizationAttempt();
    this.authorizationInBrowser = false;
    this.authorizationRetry = false;
    this.authorizing = false;
  }

  private restoreAuthorizationSettings(): void {
    if (!this.authorizationReturnToAccount) return;
    this.authorizationReturnToAccount = false;
    this.switchSettingsSection('account');
    this.settingsVisible = true;
  }

  private showPendingAuthorizationSuccess(): void {
    if (!this.visible || !this.authorizationSuccessPending) return;
    this.authorizationSuccessPending = false;
    this.toast(this.label('已登录 DeepSeek API 账号', 'Signed in to DeepSeek API account'));
  }

  private resetAuthorizationAttempt(): void {
    this.authAttempt++;
    this.authorizationLoopback.stop();
    this.accountController.cancel();
    this.authorizationUrl = '';
  }

  private offerAuthorizationRetry(message: string): void {
    this.resetAuthorizationAttempt();
    this.authorizationStatus = message;
    this.authorizationRetry = true;
  }

  private interceptAuthorization(target: string, mainFrame: boolean): boolean {
    if (this.accountController.isRedirect(target)) {
      if (!this.authorizationInBrowser) this.handleAuthorizationCallback(target, this.authAttempt);
      return true;
    }
    try {
      const location = url.URL.parseURL(target);
      if (location.protocol !== 'https:' || location.username || location.password ||
        (location.port && location.port !== '443')) return true;
      if (location.hostname === 'platform.deepseek.com') return false;
      if (mainFrame && this.authorizationUrl) {
        this.authorizationStatus = this.label('请使用系统浏览器完成第三方登录', 'Use your browser to finish third-party sign-in.');
      }
      return true;
    } catch {
      return true;
    }
  }

  private handleAuthorizationCallback(target: string, attempt: number): boolean {
    if (!this.authorizing || attempt !== this.authAttempt || !this.accountController.canHandleRedirect(target)) return false;
    void this.consumeAuthorization(target, attempt);
    return true;
  }

  private async consumeAuthorization(target: string, attempt: number): Promise<void> {
    this.authorizationStatus = this.label('正在确认授权…', "Completing authorization…");
    try {
      const account = await this.accountController.handleRedirect(target);
      if (!account || attempt !== this.authAttempt) {
        return;
      }
      const settings = this.settingsSnapshot();
      settings.authMode = 'deepseek-account';
      settings.signedOut = false;
      settings.attachmentBinding = util.generateRandomUUID(true);
      const context = this.host();
      this.storingAccount = true;
      try {
        await saveNativeAccount(account);
        try {
          await this.settingsStore.save(context, settings);
        } catch (error) {
          await saveNativeAccount(this.account).catch(() => {});
          throw error as Error;
        }
      } finally {
        this.storingAccount = false;
      }
      if (attempt !== this.authAttempt) return;
      this.account = account;
      this.settings = settings;
      this.onboardingView = 'home';
      this.closeAuthorization();
      if (!this.offerMigrationPrompt()) this.restoreAuthorizationSettings();
      this.authorizationSuccessPending = true;
      this.showPendingAuthorizationSuccess();
      void this.refreshBalance();
    } catch (error) {
      if (attempt === this.authAttempt) {
        const message = this.label('换取账号令牌失败，请重试', 'Could not get an account token. Please try again.');
        if (error instanceof NativeDeepSeekExchangeError && !this.authorizationInBrowser) {
          this.resetAuthorizationAttempt();
          void this.loadAuthorization(false, true);
        } else {
          this.offerAuthorizationRetry(error instanceof NativeDeepSeekExchangeError ? message :
            this.label('DeepSeek 授权未完成，请重试', 'DeepSeek authorization did not complete. Please try again.'));
        }
        this.toast((error as Error).message || message);
      }
    }
  }

  private async enableAccount(): Promise<void> {
    if (!this.account) {
      return;
    }
    const settings = this.settingsSnapshot();
    settings.authMode = 'deepseek-account';
    settings.attachmentBinding = util.generateRandomUUID(true);
    try {
      await this.settingsStore.save(this.host(), settings);
      this.settings = settings;
      void this.refreshBalance();
    } catch {
      this.toast(this.label('无法保存设置', "Unable to save settings"));
    }
  }

  private async completeRankChordLogin(session: NativeRankChordSession, isNewUser: boolean): Promise<void> {
    this.rcSession = session;
    this.rcLoginVisible = false;
    const settings = this.settingsSnapshot();
    settings.authMode = 'rankai-free';
    settings.signedOut = false;
    settings.attachmentBinding = util.generateRandomUUID(true);
    try {
      await this.settingsStore.save(this.host(), settings);
      this.settings = settings;
      this.onboardingView = 'home';
      this.resetBalance(true);
      this.toast(isNewUser ?
        this.label('已注册并登录 RankChord 账号', 'RankChord Account created & signed in') :
        this.label('已登录 RankChord 账号', 'Signed in to RankChord Account'));
      if (!settings.migrationPromptHandled) {
        this.migrationPromptVisible = true;
      }
      void this.syncRankChordOnActive(true);
    } catch {
      this.toast(this.label('无法保存设置', 'Unable to save settings'));
    }
  }

  private async syncRankChordOnActive(forceExchange: boolean = false): Promise<void> {
    if (!this.isRankChordSignedIn() || !this.rcSession || this.signingOut) return;
    const context = this.host();
    let current: NativeRankChordSession | null = this.rcSession;
    if (!current.rankaiApiKey) {
      current = await this.rcController.exchangeManagedRankAIKey(context, current, forceExchange);
      if (!current) {
        this.rcSession = null;
        if (this.settings.authMode === 'rankai-free') {
          this.settings.authMode = this.account ? 'deepseek-account' : 'api-key';
        }
        return;
      }
      this.rcSession = current;
    }
    if (current.rankaiApiKey) {
      const outcome = await this.rcController.runDailyCheckin(context, current, false);
      if (outcome && this.rcSession) {
        if (this.rcSession.dailyQuotaMode !== outcome.mode) {
          const updated: NativeRankChordSession = {
            accessToken: this.rcSession.accessToken,
            refreshToken: this.rcSession.refreshToken,
            accessExpiresAt: this.rcSession.accessExpiresAt,
            sessionId: this.rcSession.sessionId,
            user: this.rcSession.user,
            rankaiApiKey: this.rcSession.rankaiApiKey,
            rankaiKeyId: this.rcSession.rankaiKeyId,
            dailyQuotaMode: outcome.mode,
          };
          this.rcSession = updated;
          void saveNativeRankChordSession(context, updated).catch(() => {});
        }
        if (isRankAIDailyGrantMode(outcome.mode) && outcome.granted && outcome.grantedCreditsDisplay) {
          void this.refreshBalance(true);
          this.toast(this.label(
            `今日首次登录已获赠 ¥${outcome.grantedCreditsDisplay}，当日 24:00 前有效`,
            `Daily gift received: ¥${outcome.grantedCreditsDisplay} (valid until 24:00 CST)`
          ));
        }
      }
      void this.refreshBalance();
    }
    const refreshed = await this.rcController.fetchMe(context, current, false);
    if (refreshed) {
      this.rcSession = refreshed;
    } else if (this.rcSession) {
      this.rcSession = null;
      if (this.settings.authMode === 'rankai-free') {
        this.settings.authMode = this.account ? 'deepseek-account' : 'api-key';
      }
    }
  }

  private async logoutRankChord(): Promise<void> {
    const prev = this.rcSession;
    this.rcSession = null;
    this.resetBalance(true);
    if (this.settings.authMode === 'rankai-free') {
      const settings = this.settingsSnapshot();
      settings.authMode = this.account ? 'deepseek-account' : 'api-key';
      settings.attachmentBinding = util.generateRandomUUID(true);
      try {
        await this.settingsStore.save(this.host(), settings);
        this.settings = settings;
      } catch {
        // Continue clearing session even if settings save fails.
      }
    }
    void this.rcController.logout(this.host(), prev, false);
    void this.refreshBalance(true);
    this.toast(this.label('已退出 RankChord 账号', 'Signed out of RankChord Account'));
    if (!this.authenticated()) {
      this.settingsVisible = false;
    }
  }

  private async enableRankAIFree(): Promise<void> {
    if (!this.isRankChordSignedIn()) {
      this.rcLoginVisible = true;
      return;
    }
    const settings = this.settingsSnapshot();
    settings.authMode = 'rankai-free';
    settings.signedOut = false;
    settings.attachmentBinding = util.generateRandomUUID(true);
    try {
      await this.settingsStore.save(this.host(), settings);
      this.settings = settings;
      this.resetBalance(true);
      void this.refreshBalance(true);
      this.toast(this.label('已切换为 RankAI 免费额度', 'Switched to RankAI Free Quota'));
    } catch {
      this.toast(this.label('无法保存设置', "Unable to save settings"));
    }
  }

  private async disableRankAIFree(): Promise<void> {
    const settings = this.settingsSnapshot();
    settings.authMode = this.account ? 'deepseek-account' : 'api-key';
    settings.attachmentBinding = util.generateRandomUUID(true);
    try {
      await this.settingsStore.save(this.host(), settings);
      this.settings = settings;
      void this.refreshBalance(true);
      this.toast(this.label('已切回原有账号配置', 'Switched back to previous account'));
      if (!this.authenticated()) {
        this.settingsVisible = false;
      }
    } catch {
      this.toast(this.label('无法保存设置', "Unable to save settings"));
    }
  }

  private async enableApiKeyMode(): Promise<void> {
    if (!this.settings.apiKey.trim()) {
      return;
    }
    const settings = this.settingsSnapshot();
    settings.authMode = 'api-key';
    settings.attachmentBinding = util.generateRandomUUID(true);
    try {
      await this.settingsStore.save(this.host(), settings);
      this.settings = settings;
      void this.refreshBalance(true);
    } catch {
      this.toast(this.label('无法保存设置', "Unable to save settings"));
    }
  }

  private async logoutAccount(): Promise<void> {
    const account = this.account;
    try {
      await saveNativeAccount(null);
      this.account = null;
      this.resetBalance(true);
      if (this.settings.authMode === 'deepseek-account') {
        this.settings.authMode = (!this.settings.apiKey.trim() && this.isRankChordSignedIn())
          ? 'rankai-free' : 'api-key';
      }
      this.settings.attachmentBinding = util.generateRandomUUID(true);
      await this.saveSettings();
      void this.refreshBalance();
      if (!this.authenticated()) {
        this.settingsVisible = false;
      }
      void this.accountController.logout(account?.token ?? '', 'zh_CN');
    } catch {
      this.toast(this.label('退出登录失败，请重试', "Couldn't sign out. Please try again."));
    }
  }

  private confirmSignOutAll(): void {
    if (this.signingOut || this.settingsVerifying || this.authorizing || this.backupBusy) return;
    void this.getUIContext().getPromptAction().showDialog({
      title: this.label('确认退出登录？', 'Sign Out?'),
      message: this.label(
        '退出后将清除本机保存的登录状态与 API 密钥，本地聊天记录仍会保留在设备中。',
        'Signing out clears saved credentials on this device. Your local chat history will be preserved.'
      ),
      buttons: [
        { text: this.label('取消', 'Cancel'), color: '#61666B' },
        { text: this.label('退出登录', 'Sign Out'), color: '#EC1313' },
      ],
    }).then((res) => {
      if (res.index === 1) {
        void this.signOutAll();
      }
    }).catch(() => {});
  }

  private openRankChordProfileEditor(): void {
    if (!this.rcSession) return;
    this.rcProfileNickname = this.rcSession.user.nickname || this.rcSession.user.username || '';
    this.rcProfileVisible = true;
  }

  private async saveRankChordNickname(): Promise<void> {
    if (!this.rcSession || this.rcProfileSaving) return;
    const trimmed = this.rcProfileNickname.trim();
    if (!trimmed) {
      this.toast(this.label('昵称不能为空', 'Nickname cannot be empty'));
      return;
    }
    this.rcProfileSaving = true;
    try {
      const updated = await this.rcController.updateProfile(this.host(), this.rcSession, trimmed);
      this.rcSession = updated;
      this.rcProfileVisible = false;
      this.toast(this.label('已更新个人资料', 'Profile updated'));
    } catch (err) {
      this.toast((err as Error).message || this.label('保存资料失败', 'Unable to update profile'));
    } finally {
      this.rcProfileSaving = false;
    }
  }

  private async pickAndUploadRankChordAvatar(): Promise<void> {
    if (!this.rcSession || this.rcProfileSaving) return;
    try {
      const context = this.host();
      let uri = '';
      try {
        const photoOpts = new photoAccessHelper.PhotoSelectOptions();
        photoOpts.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
        photoOpts.maxSelectNumber = 1;
        const photoRes = await new photoAccessHelper.PhotoViewPicker().select(photoOpts);
        uri = photoRes.photoUris[0] ?? '';
      } catch {
        const docOpts = new picker.DocumentSelectOptions();
        docOpts.maxSelectNumber = 1;
        docOpts.fileSuffixFilters = ['图片|.jpg,.jpeg,.png,.webp'];
        const selected = await new picker.DocumentViewPicker(context).select(docOpts);
        uri = selected[0] ?? '';
      }
      if (!uri) return;
      this.rcProfileSaving = true;
      const file = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
      let bytes: ArrayBuffer;
      let mime = 'image/jpeg';
      try {
        const imgSource = image.createImageSource(file.fd);
        try {
          const info = await imgSource.getImageInfo();
          const w = info.size.width;
          const h = info.size.height;
          if (w > 0 && h > 0) {
            const side = Math.min(w, h);
            const target = Math.min(512, side);
            const pixelMap = await imgSource.createPixelMap({
              desiredRegion: {
                size: { width: side, height: side },
                x: Math.floor((w - side) / 2),
                y: Math.floor((h - side) / 2),
              },
              desiredSize: { width: target, height: target },
            });
            const packer = image.createImagePacker();
            try {
              bytes = await packer.packToData(pixelMap, { format: 'image/jpeg', quality: 85 });
              mime = 'image/jpeg';
            } finally {
              await packer.release().catch(() => {});
              await pixelMap.release().catch(() => {});
            }
          } else {
            throw new Error('Invalid image dimensions');
          }
        } catch {
          // Fallback to raw read when image decoder cannot decode the selected file.
          const stat = await fileIo.stat(file.fd);
          if (stat.size <= 0 || stat.size > 2 * 1024 * 1024) {
            this.toast(this.label('头像图片不能超过 2 MB', 'Avatar image must be 2 MB or smaller'));
            return;
          }
          bytes = new ArrayBuffer(stat.size);
          let readTotal = 0;
          const targetView = new Uint8Array(bytes);
          while (readTotal < stat.size) {
            const chunk = new ArrayBuffer(Math.min(256 * 1024, stat.size - readTotal));
            const n = await fileIo.read(file.fd, chunk);
            if (n <= 0) break;
            targetView.set(new Uint8Array(chunk, 0, n), readTotal);
            readTotal += n;
          }
          const lower = uri.toLowerCase();
          mime = lower.endsWith('.png') ? 'image/png' : (lower.endsWith('.webp') ? 'image/webp' : 'image/jpeg');
        } finally {
          await imgSource.release().catch(() => {});
        }
      } finally {
        await fileIo.close(file);
      }
      if (bytes.byteLength <= 0 || bytes.byteLength > 2 * 1024 * 1024) {
        this.toast(this.label('头像图片不能超过 2 MB', 'Avatar image must be 2 MB or smaller'));
        return;
      }
      const updated = await this.rcController.uploadAvatar(context, this.rcSession, bytes, mime);
      this.rcSession = updated;
      this.toast(this.label('已更新头像', 'Avatar updated'));
    } catch (err) {
      this.toast((err as Error).message || this.label('上传头像失败', 'Unable to upload avatar'));
    } finally {
      this.rcProfileSaving = false;
    }
  }

  private async signOutAll(): Promise<void> {
    if (this.signingOut || this.settingsVerifying || this.authorizing || this.backupBusy) return;
    this.signingOut = true;
    const context = this.host();
    const account = this.account;
    const rcSession = this.rcSession;
    const settings = this.settingsSnapshot();
    settings.apiKey = '';
    settings.credentialDraft = null;
    settings.authMode = 'api-key';
    settings.signedOut = true;
    settings.attachmentBinding = util.generateRandomUUID(true);
    try {
      await this.settingsStore.markSignedOut(context);
      const locale = settings.locale === 'en-US' ? 'en_US' : 'zh_CN';
      this.settings = settings;
      this.account = null;
      this.rcSession = null;
      this.resetBalance(true);
      this.stopVoice();
      this.closeMessageEditor();
      this.cancelAllReplies();
      this.onboardingView = 'home';
      this.settingsKey = '';
      this.settingsVisible = false;
      this.rcLoginVisible = false;
      this.migrationPromptVisible = false;
      this.setDrawer(false);
      void this.accountController.logout(account?.token ?? '', locale);
      void this.rcController.logout(context, rcSession, false);
      const results = await Promise.allSettled([saveNativeAccount(null), this.settingsStore.save(context, settings)]);
      if (results.some((result: PromiseSettledResult<void>): boolean => result.status === 'rejected')) {
        this.toast(this.label('已退出登录，本地凭据清理将在下次启动时重试',
          'Signed out. Local credential cleanup will retry at next launch.'));
      }
    } catch {
      this.toast(this.label('退出登录失败，请重试', "Couldn't sign out. Please try again."));
    } finally {
      this.signingOut = false;
    }
  }

  private async openLink(target: string): Promise<void> {
    try {
      await this.host().openLink(target, { appLinkingOnly: false });
    } catch {
      this.toast(this.label('无法打开链接', "Unable to open link"));
    }
  }

  private session(id: string | null = this.history.activeId): NativeConversation | undefined {
    return this.history.sessions.find((item: NativeConversation): boolean => item.id === id);
  }

  private trimConversationCache(limitOverride?: number): void {
    if (!this.loaded || !this.visible || this.backupBusy || this.migrationInProgress || this.reloadingMigratedHistory ||
      this.deletingSessions || this.signingOut || this.draftSaving || this.selecting || this.sidebarMetadataLoads > 0 ||
      this.historyWritesPending > 0 || this.hasPendingHistorySave()) return;
    const protectedIds = new Set<string>(this.retryingConversationIds);
    if (this.history.activeId) protectedIds.add(this.history.activeId);
    if (this.visibleSession) protectedIds.add(this.visibleSession.id);
    if (this.renamingId) protectedIds.add(this.renamingId);
    for (const reply of this.replies) protectedIds.add(reply.sessionId);
    this.stoppedUploadReplies.forEach((reply: NativeReply): void => { protectedIds.add(reply.sessionId); });
    const ids = this.conversationCache.evictable(this.history.sessions, protectedIds, limitOverride);
    if (!ids.length) return;
    for (const id of ids) this.conversationCache.forget(id);
    this.storage.forgetConversationImageCache(this.host(), ids);
    const evicted = new Set<string>(ids);
    this.history = {
      activeId: this.history.activeId,
      sessions: this.history.sessions.map<NativeConversation>((session: NativeConversation): NativeConversation =>
        evicted.has(session.id) ? unloadedConversation(session) : session),
    };
  }

  private async retryConversation(id: string): Promise<void> {
    const previous = this.session(id);
    if (!(previous?.unloaded || previous?.unreadable) || !this.canModifyHistory() || this.deletingSessions ||
      this.retryingConversationIds.includes(id)) return;
    this.retryingConversationIds = [...this.retryingConversationIds, id];
    try {
      const recovered = await this.storage.loadConversation(this.host(), id, !previous.unreadable, true);
      if (this.deletingSessionIds.has(id) || this.session(id) !== previous) return;
      this.history = upsertConversation(this.history, recovered);
      this.conversationCache.confirm(this.history.sessions, new Set<string>([id]));
      if (this.history.activeId !== id) this.conversationCache.touch(id);
      if (this.history.activeId === id) {
        if (!this.applyPendingJumpIfReady()) {
          this.scrollToLatest();
        }
      }
      if (this.removedDraftFiles.size > 0) this.scheduleDraftSave(true);
    } catch {
      if (previous.unloaded && !this.deletingSessionIds.has(id) && this.session(id) === previous) {
        const unreadable: NativeConversation = {
          id: previous.id, title: previous.title, createdAt: previous.createdAt, updatedAt: previous.updatedAt,
          pinnedAt: previous.pinnedAt, rootMessageId: null, messages: [], unreadable: true,
        };
        this.history = upsertConversation(this.history, unreadable);
      }
    } finally {
      this.retryingConversationIds = this.retryingConversationIds.filter((pending: string): boolean => pending !== id);
      this.trimConversationCache();
    }
  }

  private async loadHistoryBodies(): Promise<void> {
    if (!this.history.sessions.some((session: NativeConversation): boolean => session.unloaded === true)) return;
    const stored = await this.storage.loadConversations(this.host());
    const byId = new Map<string, NativeConversation>();
    for (const session of stored.sessions) byId.set(session.id, session);
    const restored = new Set<string>();
    const sessions = this.history.sessions.map<NativeConversation>((session: NativeConversation): NativeConversation => {
      const body = session.unloaded ? byId.get(session.id) : undefined;
      if (!body) return session;
      restored.add(session.id);
      return body;
    });
    if (sessions.some((session: NativeConversation): boolean => session.unloaded === true)) {
      throw new Error('Missing native conversation body');
    }
    this.history = { sessions, activeId: this.history.activeId };
    this.conversationCache.confirm(this.history.sessions, restored);
  }

  private reply(id: string | null = this.history.activeId): NativeReply | undefined {
    return this.replies.find((item: NativeReply): boolean => item.sessionId === id);
  }

  private messages(): NativeConversationMessage[] {
    const session = this.session();
    return session === this.visibleSession ? this.messagePath : session ? visibleMessages(session) : [];
  }

  private syncHistoryViews(): void {
    this.syncMessageList();
    if (this.sidebarHistorySource !== this.history.sessions) this.refreshSidebarHistory();
    this.syncContinuationState();
  }

  private syncMessageList(): void {
    const session = this.session();
    if (session === this.visibleSession) return;
    const previousSession = this.visibleSession;
    const sessionChanged = session?.id !== this.visibleSession?.id;
    const previousLastId = this.messagePath[this.messagePath.length - 1]?.id;
    if (sessionChanged) {
      if (session) this.conversationCache.touch(session.id);
      this.cancelLatestScroll();
      this.branchScrollAnchor.cancel();
      this.messageLimit = CHAT_PAGE_SIZE;
      this.rangeFromTop = false;
      this.customWindowStart = -1;
      this.customWindowEnd = -1;
      this.firstVisibleRow = 0;
      this.listViewportHeight = 0;
      this.messageActionsId = '';
      this.hoveredMessageId = '';
      this.expandedImageMessageIds = [];
      this.followLatest = true;
    }
    this.visibleSession = session;
    this.messagePath = session ? visibleMessages(session) : [];
    if (sessionChanged || previousLastId !== this.messagePath[this.messagePath.length - 1]?.id) {
      this.closeSources();
    }
    this.visibleMessageCount = this.messagePath.length;
    this.updateMessageWindow(!sessionChanged);
    if (sessionChanged) {
      if (previousSession && previousSession.messages.length >= 400) {
        clearNativeMarkdownBlockCache();
        clearNativeCodeHighlightCache();
        clearNativeTokenEstimateCache();
      }
      this.trimConversationCache();
    }
  }

  private updateMessageWindow(keepReplyView: boolean = true): void {
    const total = this.messagePath.length;
    let range: NativeMessageRange;
    if (this.customWindowStart >= 0 && this.customWindowEnd > this.customWindowStart && total > 0) {
      const start = Math.max(0, Math.min(this.customWindowStart, total - 1));
      const end = Math.max(start + 1, Math.min(this.customWindowEnd, total));
      range = { start, end };
    } else {
      range = nativeMessageRange(total, this.messageLimit, this.rangeFromTop);
    }
    this.messageRange = range;
    this.earlierCount = range.start;
    this.laterCount = total - range.end;
    this.messageList.update(this.messagePath, range, keepReplyView);
  }

  private applyPendingJumpIfReady(): boolean {
    const targetId = this.pendingJumpMessageId;
    if (!targetId) return false;
    const session = this.session();
    if (!session || session.unloaded || session.unreadable || this.messagePath.length === 0) return false;
    const targetIdx = this.messagePath.findIndex((m: NativeConversationMessage): boolean => m.id === targetId);
    this.pendingJumpMessageId = '';
    if (targetIdx < 0) return false;
    const total = this.messagePath.length;
    const start = Math.max(0, targetIdx - 16);
    const end = Math.min(total, start + CHAT_PAGE_SIZE);
    this.customWindowStart = start;
    this.customWindowEnd = end;
    this.followLatest = false;
    this.updateMessageWindow(false);
    const listIdx = (targetIdx - this.messageRange.start) + Number(this.earlierCount > 0);
    const activeId = this.history.activeId;
    setTimeout((): void => {
      if (this.history.activeId === activeId && this.visible) {
        try {
          this.scroller.scrollToIndex(listIdx, false, ScrollAlign.CENTER);
        } catch {
          // Ignore scroll race.
        }
        this.triggerJumpParagraphBlink(targetId);
      }
    }, 64);
    return true;
  }

  private triggerJumpParagraphBlink(targetId: string): void {
    if (this.jumpBlinkTimer >= 0) {
      clearTimeout(this.jumpBlinkTimer);
      this.jumpBlinkTimer = -1;
    }
    this.blinkingJumpMessageId = targetId;
    this.blinkingJumpPhaseOn = false;
    let step = 0;
    const runNext = (): void => {
      if (!this.visible || this.blinkingJumpMessageId !== targetId) {
        this.blinkingJumpPhaseOn = false;
        this.jumpBlinkTimer = -1;
        return;
      }
      if (step >= 6) {
        this.blinkingJumpPhaseOn = false;
        this.blinkingJumpMessageId = '';
        this.jumpBlinkTimer = -1;
        return;
      }
      const turnOn = (step % 2) === 0;
      step++;
      this.getUIContext().animateTo({ duration: turnOn ? 180 : 210, curve: Curve.EaseInOut }, () => {
        this.blinkingJumpPhaseOn = turnOn;
      });
      this.jumpBlinkTimer = setTimeout(runNext, turnOn ? 240 : 215);
    };
    this.jumpBlinkTimer = setTimeout(runNext, 240);
  }

  private clearPullUpHoldTimer(): void {
    if (this.pullUpHoldTimer >= 0) {
      clearTimeout(this.pullUpHoldTimer);
      this.pullUpHoldTimer = -1;
    }
  }

  private atStrictBottomForPullUp(): boolean {
    if (this.laterCount > 0 || this.smoothScrollMode !== 'none') return false;
    if (this.scroller.isAtEnd()) return true;
    const index = this.messageList.totalCount() - 1 + Number(this.earlierCount > 0);
    if (index < 0 || this.listViewportHeight <= 0) return index < 0;
    const frame = this.scroller.getItemRect(index);
    const padEnd = this.floatingImmersiveChat() && this.viewportHeight > 260 ? Math.max(124, this.composerHeight + 14) : 16;
    return frame.height > 0 && (frame.y + frame.height + padEnd - this.listViewportHeight) <= 4;
  }

  private nearListEnd(): boolean {
    if (this.laterCount > 0) return false;
    if (this.scroller.isAtEnd()) return true;
    const index = this.messageList.totalCount() - 1 + Number(this.earlierCount > 0);
    if (index < 0 || this.listViewportHeight <= 0) return index < 0;
    const frame = this.scroller.getItemRect(index);
    return frame.height > 0 && frame.y + frame.height - this.listViewportHeight < CHAT_STICKY_THRESHOLD;
  }

  private nearListStart(): boolean {
    const pager = this.scroller.getItemRect(0);
    const offset = pager.height > 0 ? -pager.y : this.scroller.currentOffset()?.yOffset;
    return offset !== undefined && offset < CHAT_PAGE_THRESHOLD;
  }

  private restoreListPosition(index: number, top: number): void {
    this.cancelLatestScroll();
    if (this.anchorTimer >= 0) clearTimeout(this.anchorTimer);
    const sessionId = this.history.activeId;
    this.anchorTimer = setTimeout(() => {
      this.anchorTimer = -1;
      if (sessionId === this.history.activeId && this.visible) {
        this.scroller.scrollToIndex(index, false, ScrollAlign.START, { extraOffset: LengthMetrics.vp(-top) });
      }
    }, 0);
  }

  private loadMoreMessages(earlier: boolean): void {
    if ((earlier ? this.earlierCount : this.laterCount) <= 0) return;
    const header = Number(this.earlierCount > 0);
    const row = Math.max(header, this.firstVisibleRow);
    const top = this.scroller.getItemRect(row).y;
    const messageIndex = this.messageRange.start + row - header;
    this.followLatest = false;
    if (this.customWindowStart >= 0 && this.customWindowEnd > this.customWindowStart) {
      if (earlier) {
        this.customWindowStart = Math.max(0, this.customWindowStart - CHAT_PAGE_SIZE);
      } else {
        const nextEnd = Math.min(this.messagePath.length, this.customWindowEnd + CHAT_PAGE_SIZE);
        if (nextEnd >= this.messagePath.length) {
          const keepCount = Math.max(CHAT_PAGE_SIZE, this.messagePath.length - this.customWindowStart);
          this.customWindowStart = -1;
          this.customWindowEnd = -1;
          this.rangeFromTop = false;
          this.messageLimit = keepCount;
        } else {
          this.customWindowEnd = nextEnd;
        }
      }
    } else {
      this.messageLimit += CHAT_PAGE_SIZE;
    }
    this.updateMessageWindow();
    this.restoreListPosition(messageIndex - this.messageRange.start + Number(this.earlierCount > 0), top);
  }

  private jumpToNewestMessages(): void {
    this.cancelSmoothScroll();
    if (this.rangeFromTop || this.customWindowStart >= 0) {
      this.rangeFromTop = false;
      this.customWindowStart = -1;
      this.customWindowEnd = -1;
      this.messageLimit = CHAT_PAGE_SIZE;
      this.updateMessageWindow();
    }
    this.followLatest = true;
    this.startSmoothScroll('bottom');
  }

  private titlePressed(): void {
    const now = Date.now();
    if (now - this.titleTap <= 400) {
      this.titleTap = 0;
      if (this.isPushingUpNewChat) return;
      this.scrollActiveChatToTop();
    } else {
      this.titleTap = now;
    }
  }

  private observeMessageScroll(offset: number, state: ScrollState): void {
    if (offset !== 0) {
      this.dismissComposerTooltip();
      this.pullUpInnerScrolledVp += Math.abs(offset);
      if (this.pullUpInnerScrolledVp > 6) {
        this.pullUpInnerLatched = true;
      }
    }
    const nearEnd = this.nearListEnd();
    if (nearEnd) this.followLatest = true;
    if (state === ScrollState.Idle || this.anchorTimer >= 0) return;
    if (offset < 0) {
      if (!nearEnd) this.followLatest = false;
      if (!this.followLatest && this.earlierCount > 0 && this.nearListStart()) this.loadMoreMessages(true);
    } else if (offset > 0 && this.laterCount > 0) {
      const footer = this.scroller.getItemRect(this.messageList.totalCount());
      if (footer.height > 0 && footer.y + footer.height - this.listViewportHeight < CHAT_PAGE_THRESHOLD) {
        this.loadMoreMessages(false);
      }
    }
  }

  private startSmoothScroll(mode: 'top' | 'bottom'): void {
    this.cancelSmoothScroll();
    this.cancelLatestScroll();
    this.smoothScrollMode = mode;
    this.smoothScrollLastMs = Date.now();
    this.smoothScrollElapsedSec = 0;
    this.smoothScrollSpeed = 0;
    this.smoothScrollLeapfrogged = false;
    try {
      const sync = displaySync.create();
      sync.setExpectedFrameRateRange({ expected: 120, min: 30, max: 120 });
      sync.on('frame', (_info: displaySync.IntervalInfo): void => {
        this.stepSmoothScroll();
      });
      sync.start();
      this.smoothScrollSync = sync;
      return;
    } catch {
      // Fallback to 16ms timer on restricted hosts.
    }
    this.smoothScrollTimer = setInterval((): void => {
      this.stepSmoothScroll();
    }, 16);
  }

  private cancelSmoothScroll(): void {
    this.smoothScrollMode = 'none';
    if (this.smoothScrollSync) {
      try {
        this.smoothScrollSync.stop();
        this.smoothScrollSync.off('frame');
      } catch {
        // Ignore teardown errors.
      }
      this.smoothScrollSync = undefined;
    }
    if (this.smoothScrollTimer >= 0) {
      clearInterval(this.smoothScrollTimer);
      this.smoothScrollTimer = -1;
    }
  }

  private stepSmoothScroll(): void {
    if (!this.visible || this.smoothScrollMode === 'none') {
      this.cancelSmoothScroll();
      return;
    }
    const now = Date.now();
    const dt = Math.max(0.004, Math.min(0.05, (now - this.smoothScrollLastMs) / 1000));
    this.smoothScrollLastMs = now;
    this.smoothScrollElapsedSec += dt;

    const viewportH = Math.max(480, this.listViewportHeight || this.viewportHeight || 760);
    const cruiseSpeed = viewportH * 3.2;
    const minSpeed = viewportH * 0.28;

    try {
      if (this.smoothScrollMode === 'top') {
        const yOff = this.scroller.currentOffset()?.yOffset ?? 0;
        if (yOff <= 1 && this.firstVisibleRow === 0) {
          this.scroller.scrollEdge(Edge.Top);
          this.cancelSmoothScroll();
          return;
        }
        const firstRect = this.firstVisibleRow === 0 ? this.scroller.getItemRect(0) : undefined;
        const knownRemaining = firstRect && firstRect.height > 0 && firstRect.y <= 0
          ? Math.max(0, -firstRect.y)
          : (yOff < viewportH * 1.5 ? yOff : -1);
        if (knownRemaining >= 0) {
          if (knownRemaining <= 1) {
            this.scroller.scrollEdge(Edge.Top);
            this.cancelSmoothScroll();
            return;
          }
          const easeStep = knownRemaining * (1 - Math.exp(-11 * dt));
          const maxStep = Math.max(this.smoothScrollSpeed, cruiseSpeed * 0.45) * dt;
          const step = Math.min(knownRemaining, Math.max(minSpeed * dt, Math.min(easeStep, maxStep)));
          const before = yOff;
          this.scroller.scrollBy(0, -step);
          const after = this.scroller.currentOffset()?.yOffset ?? 0;
          if (Math.abs(before - after) < 0.25 && after <= 2) {
            this.cancelSmoothScroll();
          }
        } else {
          const ramp = this.smoothScrollLeapfrogged ? 1 : Math.max(0.25, Math.min(1, this.smoothScrollElapsedSec / 0.075));
          const targetSpeed = cruiseSpeed * ramp;
          this.smoothScrollSpeed += (targetSpeed - this.smoothScrollSpeed) * (1 - Math.exp(-18 * dt));
          this.scroller.scrollBy(0, -this.smoothScrollSpeed * dt);
          if (!this.smoothScrollLeapfrogged && this.smoothScrollElapsedSec >= 0.085 && this.firstVisibleRow > 14) {
            this.smoothScrollLeapfrogged = true;
            this.scroller.scrollToIndex(10, false, ScrollAlign.START);
            this.smoothScrollSpeed = cruiseSpeed;
          }
        }
      } else {
        if (this.scroller.isAtEnd()) {
          this.scroller.scrollEdge(Edge.Bottom);
          this.cancelSmoothScroll();
          return;
        }
        const total = this.messageList.totalCount() + Number(this.earlierCount > 0) + Number(this.laterCount > 0);
        const lastIdx = Math.max(0, total - 1);
        const lastRect = this.scroller.getItemRect(lastIdx);
        const knownRemaining = lastRect.height > 0
          ? Math.max(0, (lastRect.y + lastRect.height) - this.listViewportHeight + Math.max(124, this.composerHeight + 14))
          : -1;
        if (knownRemaining >= 0) {
          if (knownRemaining <= 1.5) {
            this.scroller.scrollEdge(Edge.Bottom);
            this.cancelSmoothScroll();
            return;
          }
          const easeStep = knownRemaining * (1 - Math.exp(-11 * dt));
          const maxStep = Math.max(this.smoothScrollSpeed, cruiseSpeed * 0.45) * dt;
          const step = Math.min(knownRemaining, Math.max(minSpeed * dt, Math.min(easeStep, maxStep)));
          const before = this.scroller.currentOffset()?.yOffset ?? 0;
          this.scroller.scrollBy(0, step);
          const after = this.scroller.currentOffset()?.yOffset ?? 0;
          if (this.scroller.isAtEnd() || Math.abs(after - before) < 0.25) {
            this.cancelSmoothScroll();
          }
        } else {
          const ramp = this.smoothScrollLeapfrogged ? 1 : Math.max(0.25, Math.min(1, this.smoothScrollElapsedSec / 0.075));
          const targetSpeed = cruiseSpeed * ramp;
          this.smoothScrollSpeed += (targetSpeed - this.smoothScrollSpeed) * (1 - Math.exp(-18 * dt));
          this.scroller.scrollBy(0, this.smoothScrollSpeed * dt);
          if (!this.smoothScrollLeapfrogged && this.smoothScrollElapsedSec >= 0.085 && (lastIdx - this.firstVisibleRow) > 14) {
            this.smoothScrollLeapfrogged = true;
            this.scroller.scrollToIndex(Math.max(0, lastIdx - 10), false, ScrollAlign.START);
            this.smoothScrollSpeed = cruiseSpeed;
          }
        }
      }
    } catch {
      this.cancelSmoothScroll();
    }
  }

  private scrollToLatest(): void {
    const session = this.session();
    if (!session || session.unloaded || session.unreadable || !this.visible || !this.followLatest ||
      this.laterCount > 0 || this.latestScrollQueued) return;
    const generation = this.latestScrollGeneration;
    const id = session.id;
    this.latestScrollQueued = true;
    this.getUIContext().postFrameCallback(new AfterRenderCallback((): void => {
      if (generation !== this.latestScrollGeneration) return;
      this.latestScrollQueued = false;
      if (this.visible && this.history.activeId === id && this.followLatest && this.laterCount === 0) {
        if (this.reply() && this.listViewportHeight > 0 && !this.scroller.isAtEnd()) {
          const lastIdx = Math.max(0, this.messageList.totalCount() - 1 + Number(this.earlierCount > 0));
          const rect = this.scroller.getItemRect(lastIdx);
          const padEnd = this.floatingImmersiveChat() && this.viewportHeight > 260 ? Math.max(124, this.composerHeight + 14) : 16;
          if (rect.height > 0) {
            const overflow = (rect.y + rect.height + padEnd) - this.listViewportHeight;
            const lowPerf = isHarmonyLowPerfDevice();
            const minOverflow = lowPerf ? 3 : 1;
            if (overflow > minOverflow && overflow < 260) {
              const step = lowPerf
                ? Math.min(overflow, Math.max(8, overflow * 0.62))
                : Math.min(overflow, Math.max(2, overflow * 0.35));
              this.scroller.scrollBy(0, step);
              if (overflow - step > (lowPerf ? 3 : 1.5)) this.scrollToLatest();
              return;
            }
          }
        }
        this.scroller.scrollEdge(Edge.Bottom);
      }
    }));
  }

  private cancelLatestScroll(): void {
    this.latestScrollGeneration++;
    this.latestScrollQueued = false;
  }

  private cancelLatestScrollOnInput(source: ScrollSource): void {
    if (source === ScrollSource.DRAG || source === ScrollSource.FLING ||
      source === ScrollSource.OTHER_USER_INPUT || source === ScrollSource.SCROLL_BAR ||
      source === ScrollSource.SCROLL_BAR_FLING) {
      if (this.latestScrollQueued) this.cancelLatestScroll();
      if (this.smoothScrollMode !== 'none') this.cancelSmoothScroll();
    }
  }

  private canPullUpNewChat(): boolean {
    if (this.activeBinding()?.mode === 'character_chat') return false;
    return this.settings.pullUpNewChat &&
      this.history.activeId !== null &&
      this.messages().length > 0 &&
      !this.isPushingUpNewChat &&
      !this.reply() &&
      !this.drawerOpen &&
      !this.inlineCameraOpen &&
      !this.editId &&
      !this.settingsVisible &&
      !this.contextSheetVisible &&
      !this.characterStudioSheetVisible &&
      !this.projectStudioSheetVisible &&
      this.laterCount === 0;
  }

  private rubberBandPullUpVp(rawVp: number): number {
    if (rawVp <= 0) return 0;
    const maxVisual = 56;
    const coeff = 0.30;
    return (rawVp * coeff * maxVisual) / (rawVp * coeff + maxVisual);
  }

  private evalPushUpEase(t: number): number {
    // cubic-bezier(0.22, 1, 0.36, 1)
    if (t <= 0) return 0;
    if (t >= 1) return 1;
    let u = t;
    for (let i = 0; i < 6; i++) {
      const inv = 1 - u;
      const x = 3 * inv * inv * u * 0.22 + 3 * inv * u * u * 0.36 + u * u * u;
      const dx = 3 * inv * inv * 0.22 + 6 * inv * u * (0.36 - 0.22) + 3 * u * u * (1 - 0.36);
      if (Math.abs(x - t) < 1e-4 || Math.abs(dx) < 1e-5) break;
      u = Math.max(0, Math.min(1, u - (x - t) / dx));
    }
    const inv = 1 - u;
    return 3 * inv * inv * u * 1.0 + 3 * inv * u * u * 1.0 + u * u * u;
  }

  private drawPullUpArc(progress: number): void {
    if (!this.pullUpArcReady) return;
    const ctx = this.pullUpArcCtx;
    const size = 15;
    ctx.clearRect(0, 0, size, size);
    const cx = size / 2;
    const cy = size / 2;
    const radius = 5.6;
    ctx.lineWidth = 1.8;
    ctx.lineCap = 'round';
    ctx.beginPath();
    ctx.arc(cx, cy, radius, 0, Math.PI * 2);
    ctx.strokeStyle = '#33808080';
    ctx.stroke();
    if (progress > 0.01) {
      ctx.beginPath();
      ctx.arc(cx, cy, radius, -Math.PI / 2, -Math.PI / 2 + Math.PI * 2 * Math.min(1, progress));
      ctx.strokeStyle = '#3964FE';
      ctx.stroke();
    }
  }

  private handleTranscriptPullTouch(event: TouchEvent): void {
    if (!event.touches || event.touches.length === 0) return;
    const touch = event.touches[0];
    if (event.type === TouchType.Down) {
      this.clearPullUpHoldTimer();
      this.pullUpStartedAtBottom = this.atStrictBottomForPullUp();
      this.pullUpChargeStartMs = 0;
      this.pullUpInnerScrolledVp = 0;
      this.pullUpInnerLatched = false;
      this.pullUpActive = false;
      this.pullUpReady = false;
      this.pullUpTouchStartX = touch.windowX;
      this.pullUpTouchStartY = touch.windowY;
      this.pullUpLastY = touch.windowY;
    } else if (event.type === TouchType.Move) {
      const dyStep = this.pullUpLastY - touch.windowY; // positive when dragging finger UP
      this.pullUpLastY = touch.windowY;
      if (!this.pullUpStartedAtBottom || !this.canPullUpNewChat() || this.pullUpInnerLatched) {
        if (this.pullUpActive || this.pullUpRawVp > 0) {
          this.clearPullUpHoldTimer();
          this.pullUpActive = false;
          this.pullUpReady = false;
          this.pullUpChargeStartMs = 0;
          this.pullUpRawVp = 0;
        }
        return;
      }
      if (!this.pullUpActive) {
        const totalUp = this.pullUpTouchStartY - touch.windowY;
        const totalHoriz = Math.abs(touch.windowX - this.pullUpTouchStartX);
        if (totalUp > 28 && totalUp > totalHoriz * 1.35 && this.atStrictBottomForPullUp()) {
          this.pullUpActive = true;
          this.pullUpChargeStartMs = Date.now();
          this.pullUpRawVp = Math.max(0, Math.min(168 * 2.2, (totalUp - 28) * 0.85));
          this.drawPullUpArc(this.pullUpRawVp / 168);
        }
      } else {
        const effRatio = Math.min(1.4, this.pullUpRawVp / 168);
        const stepDelta = dyStep > 0 ? dyStep / (1 + effRatio * 0.72) : dyStep;
        const nextRaw = Math.max(0, Math.min(168 * 2.2, this.pullUpRawVp + stepDelta));
        if (nextRaw > 0 && this.pullUpChargeStartMs <= 0) {
          this.pullUpChargeStartMs = Date.now();
        }
        this.pullUpRawVp = nextRaw;
        this.drawPullUpArc(nextRaw / 168);
        const elapsedMs = this.pullUpChargeStartMs > 0 ? (Date.now() - this.pullUpChargeStartMs) : 0;
        const reachedDistance = nextRaw >= 168;
        const heldLongEnough = this.pullUpChargeStartMs > 0 && elapsedMs >= 180;
        const readyNow = heldLongEnough && reachedDistance;
        if (readyNow && !this.pullUpReady) {
          this.clearPullUpHoldTimer();
          this.pullUpReady = true;
          triggerNativeHaptic('medium');
        } else if (reachedDistance && !this.pullUpReady && this.pullUpHoldTimer < 0) {
          const remainingMs = Math.max(16, 180 - elapsedMs);
          this.pullUpHoldTimer = setTimeout((): void => {
            this.pullUpHoldTimer = -1;
            if (this.pullUpActive && !this.pullUpReady && this.canPullUpNewChat() && this.pullUpRawVp >= 168) {
              this.pullUpReady = true;
              triggerNativeHaptic('medium');
            }
          }, remainingMs);
        } else if (!reachedDistance) {
          this.clearPullUpHoldTimer();
          if (this.pullUpReady) {
            this.pullUpReady = false;
          }
        }
        if (nextRaw <= 0.5 && dyStep < 0) {
          this.clearPullUpHoldTimer();
          this.pullUpActive = false;
          this.pullUpReady = false;
          this.pullUpChargeStartMs = 0;
          this.pullUpRawVp = 0;
        }
      }
    } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
      this.clearPullUpHoldTimer();
      if (this.pullUpActive || this.pullUpRawVp > 0.5) {
        const raw = this.pullUpRawVp;
        const visual = this.rubberBandPullUpVp(raw);
        const heldLongEnough = this.pullUpChargeStartMs > 0 && (Date.now() - this.pullUpChargeStartMs) >= 180;
        const shouldCreate = event.type === TouchType.Up &&
          (this.pullUpReady || heldLongEnough) &&
          heldLongEnough &&
          this.canPullUpNewChat() &&
          raw >= 168;
        this.pullUpActive = false;
        this.pullUpReady = false;
        this.pullUpStartedAtBottom = false;
        this.pullUpChargeStartMs = 0;
        if (shouldCreate) {
          triggerNativeHaptic('selection');
          this.pullUpRawVp = 0;
          this.triggerPushUpNewChat(visual);
        } else {
          this.getUIContext().animateTo({ curve: nativeSpringCurve(0.28, 0.72) }, () => {
            this.pullUpRawVp = 0;
          });
        }
      } else {
        this.pullUpStartedAtBottom = false;
        this.pullUpChargeStartMs = 0;
      }
    }
  }

  private stopPushUpLoop(): void {
    if (this.pushUpSync) {
      try {
        this.pushUpSync.stop();
        this.pushUpSync.off('frame');
      } catch {
        // Ignore teardown errors.
      }
      this.pushUpSync = undefined;
    }
    if (this.pushUpTimer >= 0) {
      clearInterval(this.pushUpTimer);
      this.pushUpTimer = -1;
    }
  }

  private cancelPushUpTransition(completeToNewChat: boolean): void {
    this.stopPushUpLoop();
    const wasRunning = this.isPushingUpNewChat;
    this.isPushingUpNewChat = false;
    this.pushUpProgress = 0;
    this.pushUpStartOffsetVp = 0;
    this.frozenOutgoingTitle = '';
    if (wasRunning && completeToNewChat) {
      this.activate(null);
    }
  }

  private triggerPushUpNewChat(startVisualPullVp: number = 0): void {
    this.composerFocused = false;
    this.getUIContext().getFocusController().clearFocus();
    void inputMethod.getController().stopInputSession().catch((): void => {});
    if (this.history.activeId === null || this.messages().length === 0 || !this.floatingImmersiveChat()) {
      this.activate(null);
      return;
    }
    if (this.isPushingUpNewChat) return;
    this.cancelSmoothScroll();
    this.frozenOutgoingTitle = this.session()?.title || this.label('新对话', 'New chat');
    this.pushUpStartOffsetVp = Math.max(0, startVisualPullVp);
    this.pushUpProgress = 0;
    this.isPushingUpNewChat = true;
    this.pushUpStartMs = Date.now();

    const step = (): void => {
      if (!this.isPushingUpNewChat) {
        this.stopPushUpLoop();
        return;
      }
      const elapsed = Date.now() - this.pushUpStartMs;
      const t = Math.max(0, Math.min(1, elapsed / 440));
      this.pushUpProgress = this.evalPushUpEase(t);
      if (t >= 1) {
        this.stopPushUpLoop();
        this.isPushingUpNewChat = false;
        this.pushUpProgress = 0;
        this.pushUpStartOffsetVp = 0;
        this.frozenOutgoingTitle = '';
        this.activate(null);
      }
    };

    try {
      const sync = displaySync.create();
      sync.setExpectedFrameRateRange({ expected: 120, min: 30, max: 120 });
      sync.on('frame', (_info: displaySync.IntervalInfo): void => { step(); });
      sync.start();
      this.pushUpSync = sync;
      return;
    } catch {
      // Fallback to timer.
    }
    this.pushUpTimer = setInterval(step, 16);
  }

  private activate(id: string | null, targetMessageId: string = '', newSession?: NativeConversation): void {
    if (!this.canModifyHistory()) {
      return;
    }
    this.cancelSmoothScroll();
    if (this.isPushingUpNewChat) {
      this.cancelPushUpTransition(false);
    }
    this.pullUpRawVp = 0;
    this.pullUpActive = false;
    this.pullUpReady = false;
    this.pendingJumpMessageId = targetMessageId;
    if (this.history.activeId !== id) {
      this.closeInlineCamera(true);
      this.rememberCurrentDraft();
      this.stopVoice();
      this.history = newSession ? upsertConversation(this.history, newSession, true) : selectConversation(this.history, id);
      this.syncActiveCompactionProgress();
      this.restoreDraft(id ?? '');
      if (this.draftDirty) this.scheduleDraftSave(true);
      this.closeMessageEditor();
      this.titleTap = 0;
      this.status = '';
      if (!targetMessageId) {
        this.scrollToLatest();
      }
      // A new bound chat needs a full commit; switching existing chats only changes the index.
      void this.save(this.host(), !newSession);
    }
    this.setDrawer(false);
    const selected = this.session(id);
    if (id && (selected?.unloaded || selected?.unreadable)) {
      void this.retryConversation(id);
    } else if (targetMessageId) {
      this.applyPendingJumpIfReady();
    }
    this.syncContinuationState();
  }

  private setDrawer(open: boolean): void {
    if (open) {
      this.closeInlineCamera(true);
      this.getUIContext().getFocusController().clearFocus();
      if (this.sidebarHistorySource !== this.history.sessions) this.refreshSidebarHistory();
      void this.refreshBalance();
    } else if (!this.wide()) {
      this.rememberSidebarDrawerPosition();
      this.finishSidebarRename(this.renamingId, this.renameText);
      this.resetSelection();
      this.resetSidebarWindow();
    }
    this.getUIContext().animateTo({ curve: nativeDrawerSpringCurve() }, () => {
      this.drawerOpen = open;
      this.drawerDrag = 0;
    });
  }

  private rememberSidebarDrawerPosition(): void {
    if (!this.sidebarDrawerReady || !this.drawerOpen || this.drawerProgress() <= 0 || this.wide()) return;
    const offset = this.sidebarScroller.currentOffset()?.yOffset;
    if (offset === undefined || !Number.isFinite(offset)) return;
    const first = this.sidebarDrawerFirst;
    let index = first ? visibleSidebarRowIndex(this.sidebarSections, first.index, first.itemIndexInGroup) : -1;
    if (index >= 0 && !this.sidebarRows[index]?.session) index++;
    this.sidebarDrawerPosition = {
      query: this.sidebarQuery, offset: Math.max(0, offset),
      sessionId: this.sidebarRows[index]?.session?.id ?? '', rowIndex: index,
    };
  }

  private restoreSidebarDrawerPosition(): void {
    const saved = this.sidebarDrawerPosition;
    if (!saved || saved.query !== this.sidebarQuery || saved.offset <= 0 || !this.sidebarRows.length) return;
    const index = saved.sessionId ? this.sidebarRows.findIndex((row: NativeSidebarRow): boolean =>
      row.session?.id === saved.sessionId) : -1;
    if (index >= 0 && index !== saved.rowIndex) {
      const group = this.sidebarSections.findIndex((section: NativeSidebarSection): boolean =>
        section.key === this.sidebarRows[index].groupKey);
      if (group >= 0) {
        this.sidebarScroller.scrollToItemInGroup(group, index - this.sidebarSections[group].headerIndex - 1, false);
        return;
      }
    }
    if (index < 0 && saved.rowIndex >= this.sidebarRows.length) {
      this.sidebarScroller.scrollEdge(Edge.Bottom);
    } else {
      this.sidebarScroller.scrollTo({ xOffset: 0, yOffset: saved.offset, animation: false });
    }
  }

  private resetSelection(): void {
    this.selecting = false;
    this.selectedIds = [];
    this.trimConversationCache();
  }

  private toggleSelected(id: string): void {
    this.selectedIds = this.selectedIds.includes(id) ?
      this.selectedIds.filter((item: string): boolean => item !== id) : [...this.selectedIds, id];
  }

  private refreshSidebarHistory(): void {
    const sessions = this.history.sessions;
    const directory = partitionSidebarSessions(sessions, this.studioSnapshot.bindings);
    this.sidebarHistorySource = sessions;
    this.sidebarSessions = directory.plain;
    this.sidebarProjects = directory.projects;
    this.sidebarProjectChats = directory.searchableProjects;
    if (!this.sidebarSessions.length) this.sidebarDrawerPosition = undefined;
    this.refreshSidebarGroups();
  }

  private refreshSidebarGroups(): void {
    const sessions = this.sidebarSessions ?? [];
    const gen = ++this.sidebarGroupGen;
    this.sidebarFilterGen++;
    const publish = (groups: NativeConversationGroup[]): void => {
      if (gen !== this.sidebarGroupGen) return;
      this.sidebarPreparing = false;
      this.sidebarGroups = groups;
      this.refreshSidebarResults();
      this.scheduleSidebarSearch();
    };
    if (sessions.length <= SIDEBAR_SYNC_LIMIT) {
      publish(groupConversations(sessions));
      return;
    }
    this.searchQueryGen++;
    this.sidebarSearch.cancel();
    this.sidebarPreparing = true;
    this.sidebarGroups = [];
    this.publishSidebarResults([]);
    const cancelled = (): boolean => gen !== this.sidebarGroupGen;
    void groupLargeSidebar(sessions, cancelled).then((groups: NativeConversationGroup[] | undefined): void => {
      if (groups) publish(groups);
    }).catch((): void => {
      if (cancelled()) return;
      this.sidebarPreparing = false;
      this.sidebarHistorySource = undefined;
      this.toast(this.label('无法加载会话目录', 'Unable to load chat list'));
    });
  }

  private scheduleSidebarDateRefresh(): void {
    clearTimeout(this.sidebarDateTimer);
    const now = Date.now();
    const midnight = new Date(now).setHours(24, 0, 0, 0);
    this.sidebarDateTimer = setTimeout(() => {
      this.sidebarDateTimer = -1;
      if (!this.visible) return;
      this.refreshSidebarGroups();
      this.scheduleSidebarDateRefresh();
    }, midnight - now);
  }

  private changeSidebarQuery(value: string): void {
    this.searchText = value;
    const query = normalizeSidebarQuery(value);
    if (query === this.sidebarQuery) return;
    this.sidebarQuery = query;
    this.sidebarDrawerPosition = undefined;
    this.sidebarDrawerFirst = undefined;
    this.sidebarSearchHits = new Map<string, NativeSearchHit>();
    this.sidebarLimit = SIDEBAR_HISTORY_PAGE_SIZE;
    if (query && (this.sidebarSessions?.length ?? 0) > SIDEBAR_SYNC_LIMIT) this.publishSidebarResults([]);
    this.refreshSidebarResults();
    this.sidebarScroller.scrollEdge(Edge.Top);
    this.scheduleSidebarSearch();
  }

  private scheduleSearchIndexBackfill(): void {
    if (this.searchBackfillRunning || this.searchBackfillTimer >= 0) return;
    this.searchBackfillTimer = setTimeout((): void => {
      this.searchBackfillTimer = -1;
      void this.runSearchIndexBackfill();
    }, 1200);
  }

  private async runSearchIndexBackfill(): Promise<void> {
    if (this.searchBackfillRunning || !this.loaded) return;
    this.searchBackfillRunning = true;
    try {
      const context = this.host();
      const indexed = await this.searchIndex.getIndexedRevisions(context);
      const snapshot = this.history.sessions.slice();
      for (let i = 0; i < snapshot.length; i++) {
        if (!this.loaded || this.deletingSessions) return;
        const s = snapshot[i];
        const digest = this.storage.snapshotDigest(context, s.id);
        if (!digest || indexed.get(s.id) === digest) continue;
        // Pause backfill while any AI response is actively streaming so rendering stays lock-free.
        while (this.replies.length > 0) {
          await new Promise<void>((resolve): void => { setTimeout(resolve, 600); });
          if (!this.loaded || this.deletingSessions) return;
        }
        try {
          const fullSession = (s.unloaded || s.unreadable || this.storage.committedDigest(s) !== digest)
            ? await this.storage.loadConversation(context, s.id, true)
            : s;
          if (fullSession && !fullSession.unloaded && !fullSession.unreadable) {
            await this.searchIndex.indexSessionIncremental(context, fullSession, this.storage.committedDigest(fullSession));
          }
        } catch {
          // Skip corrupt individual session without interrupting backfill.
        }
        await new Promise<void>((resolve): void => { setTimeout(resolve, this.sidebarQuery ? 30 : 1); });
      }
    } finally {
      this.searchBackfillRunning = false;
    }
  }

  private scheduleSidebarSearch(): void {
    const query = this.sidebarQuery;
    const gen = ++this.searchQueryGen;
    this.sidebarSearch.cancel();
    this.sidebarSearching = !!query && !this.sidebarPreparing;
    if (!query || this.sidebarPreparing) {
      this.sidebarSearchHits = new Map<string, NativeSearchHit>();
      return;
    }
    const context = this.host();
    const groups = sidebarSearchGroups(this.sidebarGroups, this.sidebarProjectChats);
    const cancelled = (): boolean => gen !== this.searchQueryGen;
    const publish = (hits: Map<string, NativeSearchHit>): void => {
      if (cancelled()) return;
      this.sidebarSearchHits = hits;
      this.refreshSidebarResults();
    };
    this.sidebarSearch.schedule((): void => {
      void searchHistory(context, this.storage, this.searchIndex, groups, query, this.sidebarLimit,
        cancelled, publish).then(publish).catch((): void => {
          if (!cancelled()) this.toast(this.label('无法检索本地会话', 'Unable to search local chats'));
        }).finally((): void => {
          if (!cancelled()) this.sidebarSearching = false;
        });
    });
  }

  private loadSidebarPreviews(from: number): void {
    if (!this.sidebarQuery) return;
    const hits = this.sidebarSearchHits;
    const ids: string[] = [];
    for (let i = from; i < this.sidebarRows.length; i++) {
      const row = this.sidebarRows[i].session;
      if (row && hits.get(row.id)?.deferred) ids.push(row.id);
    }
    if (!ids.length) return;
    const gen = this.searchQueryGen;
    const cancelled = (): boolean => gen !== this.searchQueryGen || hits !== this.sidebarSearchHits;
    void hydrateSearchPage(this.host(), this.storage, this.sidebarQuery, hits, ids, cancelled).then((): void => {
      if (cancelled()) return;
      this.refreshSidebarResults();
    });
  }

  private refreshSidebarResults(): void {
    const gen = ++this.sidebarFilterGen;
    const untitled = this.label('新对话', 'New chat');
    if (this.sidebarQuery && (this.sidebarSessions?.length ?? 0) > SIDEBAR_SYNC_LIMIT) {
      const cancelled = (): boolean => gen !== this.sidebarFilterGen;
      void filterLargeSidebar(this.sidebarGroups, this.sidebarQuery, untitled, this.sidebarSearchHits, cancelled)
        .then((groups: NativeConversationGroup[] | undefined): void => {
          if (groups && !cancelled()) this.publishSidebarResults(groups);
        }).catch((): void => {
          if (!cancelled()) this.toast(this.label('无法检索本地会话', 'Unable to search local chats'));
        });
      return;
    }
    this.publishSidebarResults(filterSidebarGroups(this.sidebarGroups, this.sidebarQuery, untitled,
      this.sidebarSearchHits));
  }

  private publishSidebarResults(groups: NativeConversationGroup[]): void {
    this.filteredSidebarGroups = groups;
    this.sidebarResultCount = 0;
    for (const group of this.filteredSidebarGroups) this.sidebarResultCount += group.sessions.length;
    this.updateSidebarRows();
  }

  private updateSidebarRows(): void {
    const rows = createSidebarRows(this.filteredSidebarGroups, this.sidebarLimit,
      this.sidebarQuery ? this.sidebarSearchHits : undefined);
    if (this.renamingId) {
      const previous = this.sidebarRows.find((row: NativeSidebarRow): boolean => row.session?.id === this.renamingId);
      const editing = rows.find((row: NativeSidebarRow): boolean => row.session?.id === this.renamingId);
      // Keep the focused input mounted if the reply updates the conversation title during editing.
      if (previous && editing) editing.key = previous.key;
    }
    this.sidebarRows = rows;
    this.sidebarSections = createSidebarSections(this.sidebarRows);
  }

  private sidebarSectionRows(key: string): NativeSidebarRow[] {
    return this.sidebarSections.find((section: NativeSidebarSection): boolean => section.key === key)?.rows ?? [];
  }

  private resetSidebarWindow(): void {
    if (this.sidebarLimit !== SIDEBAR_HISTORY_PAGE_SIZE) {
      this.sidebarLimit = SIDEBAR_HISTORY_PAGE_SIZE;
      this.updateSidebarRows();
    }
  }

  private maybeLoadSidebarPage(lastIndex: number): void {
    // A 44 vp item plus list spacing makes seven rows about 320 vp from the end.
    if ((this.wide() || this.drawerOpen) && lastIndex >= this.sidebarRows.length - 8 &&
      this.sidebarLimit < this.sidebarResultCount) {
      const previous = this.sidebarRows.length;
      this.sidebarLimit += SIDEBAR_HISTORY_PAGE_SIZE;
      this.updateSidebarRows();
      this.loadSidebarPreviews(previous);
    }
  }

  private deleteSessions(ids: string[], mode: NativeDeleteMode): void {
    if (!this.canModifyHistory() || this.deleteNotice || this.updateNotice) return;
    const targets = ids.filter((id: string): boolean => !!this.session(id));
    if (mode !== 'all' && targets.length === 0) return;
    this.deleteSessionIds = targets;
    this.refreshDeleteNotice(mode, targets.length, false);
    this.deleteNoticeController.open();
  }

  private refreshDeleteNotice(mode: NativeDeleteMode, count: number, busy: boolean): void {
    const compact = this.compact();
    this.deleteNotice = {
      mode, count, busy,
      locale: this.settings.locale,
      fontScale: this.appFontScale(),
      compact,
      width: Math.max(1, Math.min(380, this.viewportWidth - (compact ? 16 : 32))),
      maxHeight: Math.max(1, this.viewportHeight - (compact ? 16 : 24)),
    };
  }

  private closeDeleteNotice(close: boolean = true): void {
    if (!this.deleteNotice) return;
    this.deleteNotice = null;
    this.deleteSessionIds = [];
    if (close) this.deleteNoticeController.close();
  }

  private async confirmDeleteSessions(): Promise<void> {
    const notice = this.deleteNotice;
    if (!notice || notice.busy || !this.canModifyHistory()) return;
    const deleteAll = notice.mode === 'all';
    const ids = deleteAll ? this.history.sessions.map((session: NativeConversation): string => session.id) :
      this.deleteSessionIds.slice();
    this.backupBusy = true;
    this.refreshDeleteNotice(notice.mode, notice.count, true);
    let failed = false;
    try {
      await this.loadHistoryBodies();
      if (notice.mode === 'batch') {
        for (const id of ids) {
          try {
            await this.removeConversations([id], false);
          } catch {
            failed = true;
          }
        }
      } else {
        await this.removeConversations(ids, deleteAll);
      }
    } catch {
      failed = true;
    } finally {
      this.backupBusy = false;
      if (notice.mode === 'batch' || !failed) {
        this.resetSelection();
        this.closeDeleteNotice();
      } else if (this.deleteNotice) {
        this.refreshDeleteNotice(notice.mode, notice.count, false);
      }
      this.trimConversationCache();
    }
    if (failed) {
      this.toast(deleteAll ? this.label('删除失败，请重试', 'Failed to delete chats. Please try again.') :
        this.label('删除对话失败，请重试', 'Unable to delete this chat. Please try again.'));
    } else if (deleteAll) {
      this.toast(this.label('删除成功', 'Successfully deleted.'));
    }
  }

  private async removeConversations(ids: string[], deleteAll: boolean): Promise<void> {
    if (!this.loaded) return;
    const context = this.host();
    const deleted = new Set<string>(ids);
    this.deletingSessions = true;
    this.deletingSessionIds = deleted;
    try {
      if (deleted.size === 0) {
        if (deleteAll) await this.clearAllDrafts(context);
        return;
      }
      const stopped = this.replies.filter((reply: NativeReply): boolean => deleted.has(reply.sessionId));
      for (const id of deleted) this.cancelReply(id);
      await Promise.all(stopped.map((reply: NativeReply): Promise<void> => reply.completion ?? Promise.resolve()));

      const previous = this.history;
      const active = previous.activeId;
      const candidates = new Map<string, NativeAttachment>();
      const retained = new Set<string>();
      for (const session of previous.sessions) {
        for (const message of session.messages) {
          for (const file of message.files ?? []) {
            if (deleted.has(session.id)) {
              candidates.set(file.id, file);
            } else {
              retained.add(file.id);
            }
          }
        }
      }
      const draftIds = new Set<string>(Array.from(this.drafts.keys()));
      draftIds.add(active ?? '');
      for (const id of draftIds) {
        for (const file of this.draftItems(id)) {
          if (deleted.has(id)) {
            candidates.set(file.item.id, file.item);
          } else {
            retained.add(file.item.id);
          }
        }
      }
      const next = deleteConversations(this.historyWithPartialReplies(), ids);
      await this.storage.saveConversations(context, next);
      this.history = deleteConversations(this.history, ids);
      this.draftHistoryWrites.forEach((sessionId: string, replyId: string): void => {
        if (deleted.has(sessionId)) this.draftHistoryWrites.delete(replyId);
      });
      for (const id of deleted) {
        this.drafts.delete(id);
        this.conversationCache.forget(id);
      }
      if (active !== next.activeId) {
        this.stopVoice();
        this.restoreDraft(next.activeId ?? '');
      }
      for (const file of candidates.values()) {
        if (file.local && !retained.has(file.id)) {
          this.removedDraftFiles.set(file.id, file);
        }
      }
      this.draftDirty = true;
      if (deleteAll) {
        void this.searchIndex.clearAll(context);
        await this.clearAllDrafts(context);
      } else {
        void this.searchIndex.markSessionsDeleted(context, ids);
      }
      if (this.studioSnapshot.bindings.some((b: SessionCreationBinding): boolean => deleted.has(b.sessionId)) ||
        this.studioSnapshot.invocations.some((inv: CharacterInvocationRecord): boolean => deleted.has(inv.sessionId))) {
        await this.saveStudioSnapshot((current: CharacterStudioSnapshot): CharacterStudioSnapshot => ({
          version: current.version, characters: current.characters, creationGroups: current.creationGroups,
          worldbookEntries: current.worldbookEntries,
          bindings: current.bindings.filter((b: SessionCreationBinding): boolean => !deleted.has(b.sessionId)),
          invocations: current.invocations.filter((inv: CharacterInvocationRecord): boolean => !deleted.has(inv.sessionId)),
        }));
      }
    } finally {
      this.deletingSessions = false;
      this.deletingSessionIds.clear();
      // Persist stopped replies after a failed delete, or concurrent changes in retained chats.
      if (ids.length > 0) await this.save(context);
      if (!deleteAll) await this.persistDrafts();
    }
  }

  private async clearAllDrafts(context: common.UIAbilityContext): Promise<void> {
    this.rememberCurrentDraft();
    const originals = new Map<string, NativeAttachment>(this.removedDraftFiles);
    this.drafts.forEach((draft: NativeDraft): void => {
      for (const file of draft.files) {
        if (file.item.local) originals.set(file.item.id, file.item);
      }
    });
    await this.draftStorage.save(context, []);
    this.draftStorageReady = true;
    this.draftHistoryWrites.clear();
    this.draftUploadAttempts.clear();
    this.drafts.clear();
    this.stopVoice();
    this.restoreDraft('');
    this.draftDirty = false;
    if (this.draftSaveTimer >= 0) {
      clearTimeout(this.draftSaveTimer);
      this.draftSaveTimer = -1;
    }
    await this.removeDraftOriginals(context, Array.from(originals.values()));
  }

  private allPinned(): boolean {
    return this.selectedIds.length > 0 && this.selectedIds.every((id: string): boolean => !!this.session(id)?.pinnedAt);
  }

  private stopReply(): void {
    const reply = this.reply();
    if (!reply || reply.stopped) return;
    reply.stopped = true;
    // Keep shared attachment uploads available to later requests.
    if (reply.uploadingIds.length > 0) this.stoppedUploadReplies.set(reply.client, reply);
    reply.stopPreparing?.();
    reply.autoCompaction?.abort();
    reply.client.cancel();
    reply.resumeRetry?.();
  }

  private cancelReplyUploads(reply: NativeReply): void {
    this.stoppedUploadReplies.delete(reply.client);
    reply.uploadingIds.forEach((fileId: string) => { this.attachments.cancelUpload(fileId); });
  }

  private cancelReply(id: string): void {
    this.compactionRunners.get(id)?.abort();
    this.nextCompactionBatch.delete(id);
    this.memoryExtractions.forEach((job: NativeMemoryExtraction, characterId: string): void => {
      if (job.sessionId === id) {
        this.memoryExtractions.delete(characterId);
        job.client.cancel();
      }
    });
    const reply = this.reply(id);
    if (reply) {
      reply.stopped = true;
      this.cancelReplyUploads(reply);
      reply.stopPreparing?.();
      reply.client.cancel();
      reply.resumeRetry?.();
    }
    this.stoppedUploadReplies.forEach((stopped: NativeReply): void => {
      if (stopped.sessionId === id) this.cancelReplyUploads(stopped);
    });
  }

  private cancelAllReplies(): void {
    this.memoryExtractions.forEach((job: NativeMemoryExtraction): void => job.client.cancel());
    this.memoryExtractions.clear();
    this.nextCompactionBatch.clear();
    this.compactionRunners.forEach((runner: NativeCompactionRunner): void => runner.abort());
    this.replies.forEach((reply: NativeReply) => { this.cancelReply(reply.sessionId); });
    this.stoppedUploadReplies.forEach((reply: NativeReply) => { this.cancelReplyUploads(reply); });
  }

  private restoreDraft(id: string): void {
    const draft = this.drafts.get(id);
    this.draft = draft?.text ?? '';
    this.draftFiles = draft?.files ?? [];
    this.composerSelection = {};
    this.compactToolsOpen = false;
  }

  private rememberCurrentDraft(): void {
    const key = this.history.activeId ?? '';
    if (this.draft || this.draftFiles.length) {
      this.drafts.set(key, { text: this.draft, files: this.draftFiles });
    } else {
      this.drafts.delete(key);
    }
  }

  private async loadDrafts(context: common.UIAbilityContext): Promise<void> {
    if (this.draftStorageReady) return;
    try {
      const items = await this.draftStorage.load(context);
      for (const item of items) {
        if (item.sessionId !== null && !this.session(item.sessionId)) continue;
        const files = item.files.map<NativeDraftAttachment>((file: NativeAttachment): NativeDraftAttachment => {
          const ready = !!file.serverId && file.serverBinding === this.settings.attachmentBinding;
          return { item: file, state: ready ? 'ready' : 'failed',
            error: ready ? '' : this.label('请重试上传', 'Retry this upload'), retryable: !ready && file.local };
        });
        this.drafts.set(item.sessionId ?? '', { text: item.text, files });
      }
      this.restoreDraft(this.history.activeId ?? '');
      this.draftStorageReady = true;
    } catch {
      this.toast(this.label('无法读取已保存的草稿', 'Unable to read saved drafts'));
    }
  }

  private updateDraftText(value: string): void {
    if (value === this.draft) return;
    const wasSendable = this.draft.trim().length > 0 || this.draftFiles.length > 0;
    const willBeSendable = value.trim().length > 0 || this.draftFiles.length > 0;
    if (wasSendable !== willBeSendable) {
      this.getUIContext().animateTo({ curve: nativeSpringCurve(0.26, 0.80) }, () => {
        this.draft = value;
      });
    } else {
      this.draft = value;
    }
    this.scheduleDraftSave();
  }

  private insertComposerText(text: string, selection: TextRange, restoreFocus: boolean = false): void {
    const original = this.draft;
    const limit = original.length;
    const start = Math.max(0, Math.min(selection.start ?? limit, limit));
    const end = Math.max(start, Math.min(selection.end ?? start, limit));
    const updated = original.slice(0, start) + text + original.slice(end);
    const cursor = start + text.length;
    const id = this.history.activeId;
    this.updateDraftText(updated);
    this.composerSelection = { start: cursor, end: cursor };
    const context = this.getUIContext();
    context.postFrameCallback(new AfterRenderCallback(() => {
      if (this.history.activeId !== id || this.draft !== updated) return;
      if (restoreFocus && this.visible && !this.drawerOpen && !this.settingsVisible && !this.backupBusy) {
        context.getFocusController().requestFocus('nuwa-composer');
      }
      this.composerEditor.caretPosition(cursor);
    }));
  }

  private scheduleDraftSave(immediate: boolean = false): void {
    this.draftDirty = true;
    if (this.draftSaveTimer >= 0) clearTimeout(this.draftSaveTimer);
    if (immediate) {
      this.draftSaveTimer = -1;
      void this.persistDrafts();
      return;
    }
    this.draftSaveTimer = setTimeout(() => {
      this.draftSaveTimer = -1;
      void this.persistDrafts();
    }, 250);
  }

  private async persistDrafts(): Promise<void> {
    if (!this.loaded || this.deletingSessions || !this.draftStorageReady || this.draftSaving || !this.draftDirty ||
      this.draftHistoryWrites.size > 0) return;
    this.rememberCurrentDraft();
    const rows: NativeStoredDraft[] = [];
    this.drafts.forEach((draft: NativeDraft, id: string): void => {
      if ((id === '' || this.session(id)) && (draft.text || draft.files.length)) {
        rows.push({ sessionId: id || null, text: draft.text,
          files: draft.files.map<NativeAttachment>((file: NativeDraftAttachment): NativeAttachment => file.item) });
      }
    });
    const removed = Array.from(this.removedDraftFiles.values());
    const context = this.host();
    this.draftSaving = true;
    this.draftDirty = false;
    let saved = false;
    try {
      await this.draftStorage.save(context, rows);
      saved = true;
      await this.removeDraftOriginals(context, removed);
    } catch {
      this.draftDirty = true;
      this.toast(this.label('草稿保存失败，请重试', 'Unable to save drafts. Please try again.'));
    } finally {
      this.draftSaving = false;
      if (saved && this.draftDirty) void this.persistDrafts();
      this.trimConversationCache();
    }
  }

  private async removeDraftOriginals(context: common.UIAbilityContext, files: NativeAttachment[]): Promise<void> {
    if (!files.length) return;
    // Avoid OOM-loading hundreds of unloaded sessions just to delete a removed draft attachment;
    // skip unlinking only if unloaded/unreadable sessions could hold a shared reference.
    if (this.history.sessions.some((chat: NativeConversation): boolean => chat.unreadable === true)) return;
    const hasUnloaded = this.history.sessions.some((chat: NativeConversation): boolean => chat.unloaded === true);
    const retained = new Set<string>();
    for (const chat of this.history.sessions) {
      if (chat.unloaded) continue;
      for (const message of chat.messages) {
        for (const file of message.files ?? []) retained.add(file.id);
      }
    }
    this.drafts.forEach((draft: NativeDraft): void => {
      for (const file of draft.files) retained.add(file.item.id);
    });
    for (const file of this.draftFiles) retained.add(file.item.id);
    for (const item of files) {
      this.removedDraftFiles.delete(item.id);
      if (retained.has(item.id)) continue;
      // Newly created draft attachments have fresh UUIDs never referenced by unloaded historic sessions;
      // only skip if an older session is still unloaded and the attachment predates this launch.
      if (hasUnloaded && item.createdAt < Date.now() - 5 * 60 * 1000) continue;
      await this.attachments.remove(context, item).catch(() => {});
    }
  }

  private draftItems(id: string): NativeDraftAttachment[] {
    return (this.history.activeId ?? '') === id ? this.draftFiles : this.drafts.get(id)?.files ?? [];
  }

  private updateDraftItems(id: string, items: NativeDraftAttachment[]): void {
    if ((this.history.activeId ?? '') === id) {
      this.draftFiles = items;
    } else if (this.drafts.has(id) || id === '' || this.session(id)) {
      this.drafts.set(id, { text: this.drafts.get(id)?.text ?? '', files: items });
    }
    this.scheduleDraftSave(true);
  }

  private async loadStudio(context: common.UIAbilityContext): Promise<void> {
    try {
      await this.studioWrites;
      const stored = await this.studioStorage.load(context);
      this.studioSnapshot = resolveStudioBindings(stored, this.history.sessions);
      this.studioReadError = false;
      this.refreshSidebarHistory();
    } catch {
      this.studioReadError = true;
      this.toast(this.label('工作室读取失败，已保护原文件。请从侧栏重试。',
        'Studio could not be read. The original is protected. Retry from the sidebar.'));
    }
  }

  private async reconcileStudioLinks(): Promise<void> {
    if (this.studioReadError || !this.studioSnapshot.bindings.length) return;
    await this.saveStudioSnapshot((snapshot: CharacterStudioSnapshot): CharacterStudioSnapshot =>
      resolveStudioBindings(snapshot, this.history.sessions));
  }

  // Queue the mutation itself so simultaneous edits cannot commit two snapshots based on the same old state.
  private saveStudioSnapshot(change: (snapshot: CharacterStudioSnapshot) => CharacterStudioSnapshot | undefined): Promise<boolean> {
    const commit = async (): Promise<boolean> => {
      if (!this.loaded || this.studioReadError) {
        this.toast(this.label('工作室读取失败，已暂停写入。请从侧栏重试。',
          'Studio writes are paused. Retry loading from the sidebar.'));
        return false;
      }
      try {
        const previous = this.studioSnapshot;
        const next = change(previous);
        if (!next) return false;
        if (next === previous) return true;
        await this.studioStorage.save(this.host(), next);
        this.studioSnapshot = next;
      } catch (error) {
        this.toast((error as Error).message === 'STUDIO_SIZE_LIMIT' ?
          this.label('工作室数据超过 32 MiB，原文件已保留。请先导出备份。', 'Studio exceeds 32 MiB. Back up before retrying.') :
          this.label('工作室保存失败，原文件已保留。请检查存储空间后重试。', 'Studio save failed. Check storage and retry.'));
        return false;
      }
      // The state is already durable. A UI refresh failure cannot turn the commit
      // into a rollback and delete avatar files that are now referenced on disk.
      try {
        this.refreshSidebarHistory();
      } catch {
        this.sidebarSessions = undefined;
        this.sidebarHistorySource = undefined;
      }
      return true;
    };
    const saved = this.studioWrites.then(commit, commit);
    this.studioWrites = saved.then<void, void>(() => {}, () => {});
    return saved;
  }

  private async restoreStudioPayload(payload: StudioPackagePayload, groupId?: string): Promise<boolean> {
    const staged: string[] = [];
    let saved = false;
    try {
      await this.studioStorage.restoreAvatars(this.host(), payload, staged);
      saved = await this.saveStudioSnapshot((snapshot: CharacterStudioSnapshot): CharacterStudioSnapshot =>
        importStudioPayloadIntoSnapshot(snapshot, payload, groupId, this.history.sessions));
      return saved;
    } finally {
      if (!saved) {
        for (const path of staged) await fileIo.unlink(path).catch(() => {});
      }
    }
  }

  private saveCharacterWithLore(card: CharacterCard, groupName: string, entries: WorldbookEntry[],
    description: string = ''): Promise<boolean> {
    return this.saveStudioSnapshot((current: CharacterStudioSnapshot): CharacterStudioSnapshot => {
      const existing = current.characters.find((c: CharacterCard): boolean => c.id === card.id);
      if (existing) card.memories = existing.memories;
      let next = upsertCharacterInSnapshot(current, card);
      if (!entries.length) return next;
      const now = Date.now();
      const gid = generateStudioId();
      next = upsertGroupInSnapshot(next, {
        id: gid, name: groupName, description, characterIds: [card.id], createdAt: now, updatedAt: now,
      });
      for (const entry of entries) {
        next = upsertWorldbookInSnapshot(next, {
          id: entry.id, groupId: gid, title: entry.title, category: entry.category, content: entry.content,
          keywords: entry.keywords, activationMode: entry.activationMode, visibilityScope: entry.visibilityScope,
          allowedCharacterIds: entry.allowedCharacterIds, priority: entry.priority, enabled: entry.enabled,
          createdAt: entry.createdAt, updatedAt: entry.updatedAt,
        });
      }
      return next;
    });
  }

  private bindingForSession(sessionId: string | null): SessionCreationBinding | undefined {
    if (!sessionId) return undefined;
    for (let i = 0; i < this.studioSnapshot.bindings.length; i++) {
      if (this.studioSnapshot.bindings[i].sessionId === sessionId) {
        return this.studioSnapshot.bindings[i];
      }
    }
    return undefined;
  }

  private activeBinding(): SessionCreationBinding | undefined {
    return this.bindingForSession(this.history.activeId);
  }

  private characterById(id?: string): CharacterCard | undefined {
    if (!id) return undefined;
    for (let i = 0; i < this.studioSnapshot.characters.length; i++) {
      if (this.studioSnapshot.characters[i].id === id) return this.studioSnapshot.characters[i];
    }
    return undefined;
  }

  private projectById(id?: string): CreationGroup | undefined {
    if (!id) return undefined;
    for (let i = 0; i < this.studioSnapshot.creationGroups.length; i++) {
      if (this.studioSnapshot.creationGroups[i].id === id) return this.studioSnapshot.creationGroups[i];
    }
    return undefined;
  }

  private activeCharacter(): CharacterCard | undefined {
    const b = this.activeBinding();
    if (!b || b.mode !== 'character_chat') return undefined;
    return this.characterById(b.characterId);
  }

  private activeCreationGroup(): CreationGroup | undefined {
    const b = this.activeBinding();
    if (!b || b.mode !== 'creation_session') return undefined;
    return this.projectById(b.groupId);
  }

  private projectCast(group: CreationGroup): CharacterCard[] {
    const out: CharacterCard[] = [];
    for (let i = 0; i < group.characterIds.length; i++) {
      const c = this.characterById(group.characterIds[i]);
      if (c) out.push(c);
    }
    return out;
  }

  private projectSessions(groupId: string): NativeConversation[] {
    return this.sidebarProjects.get(groupId) ?? [];
  }

  private filteredSidebarCharacters(): CharacterCard[] {
    const q = this.sidebarQuery.trim().toLowerCase();
    if (!q) return this.studioSnapshot.characters;
    return this.studioSnapshot.characters.filter((c: CharacterCard): boolean => {
      if (c.name.toLowerCase().indexOf(q) >= 0) return true;
      for (let i = 0; i < c.aliases.length; i++) {
        if (c.aliases[i].toLowerCase().indexOf(q) >= 0) return true;
      }
      return combinedCharacterPersona(c).toLowerCase().indexOf(q) >= 0;
    });
  }

  private filteredSidebarProjects(): CreationGroup[] {
    const q = this.sidebarQuery.trim().toLowerCase();
    if (!q) return this.studioSnapshot.creationGroups;
    return this.studioSnapshot.creationGroups.filter((g: CreationGroup): boolean => {
      if (g.name.toLowerCase().indexOf(q) >= 0 || g.description.toLowerCase().indexOf(q) >= 0) return true;
      const sessions = this.projectSessions(g.id);
      for (let i = 0; i < sessions.length; i++) {
        if (sessions[i].title.toLowerCase().indexOf(q) >= 0 || this.sidebarSearchHits.has(sessions[i].id)) return true;
      }
      return false;
    });
  }

  private isProjectExpanded(groupId: string): boolean {
    if (this.sidebarQuery.trim().length > 0) return true;
    return this.expandedProjectIds.indexOf(groupId) >= 0;
  }

  private toggleProjectExpanded(groupId: string): void {
    if (this.expandedProjectIds.indexOf(groupId) >= 0) {
      this.expandedProjectIds = this.expandedProjectIds.filter((id: string): boolean => id !== groupId);
    } else {
      this.expandedProjectIds = [...this.expandedProjectIds, groupId];
    }
  }

  private invocationsForMessage(messageId: string): CharacterInvocationRecord[] {
    const out = this.liveInvocations.filter((item: CharacterInvocationRecord): boolean => item.assistantMessageId === messageId);
    for (let i = 0; i < this.studioSnapshot.invocations.length; i++) {
      if (this.studioSnapshot.invocations[i].assistantMessageId === messageId) {
        out.push(this.studioSnapshot.invocations[i]);
      }
    }
    out.sort((a: CharacterInvocationRecord, b: CharacterInvocationRecord): number => a.seqOrder - b.seqOrder);
    return out;
  }

  private upsertInvocationRecord(rec: CharacterInvocationRecord, reply: NativeReply): Promise<boolean> {
    return this.saveStudioSnapshot((current: CharacterStudioSnapshot): CharacterStudioSnapshot | undefined => {
      if (reply.stopped || this.deletingSessionIds.has(reply.sessionId) || !this.session(reply.sessionId)) return undefined;
      const records = current.invocations.filter((item: CharacterInvocationRecord): boolean => item.id !== rec.id);
      records.push(rec);
      return { version: current.version, characters: current.characters, creationGroups: current.creationGroups,
        worldbookEntries: current.worldbookEntries, bindings: current.bindings, invocations: records };
    });
  }

  private openCharacterStudio(characterId: string = '', openNew: boolean = false): void {
    this.getUIContext().getFocusController().clearFocus();
    this.characterStudioInitialId = characterId;
    this.characterStudioOpenNew = openNew;
    this.characterStudioSheetVisible = true;
  }

  private openProjectStudio(groupId: string = ''): void {
    this.getUIContext().getFocusController().clearFocus();
    this.projectStudioGroupId = groupId;
    this.projectStudioSheetVisible = true;
  }

  private async openBoundSession(session: NativeConversation, binding: SessionCreationBinding): Promise<boolean> {
    if (this.openingStudioSession || !this.canModifyHistory() || this.deletingSessions) return false;
    const from = this.history.activeId;
    this.openingStudioSession = true;
    try {
      const saved = await this.saveStudioSnapshot((current: CharacterStudioSnapshot): CharacterStudioSnapshot | undefined => {
        if (binding.characterId && !this.characterById(binding.characterId)) return undefined;
        if (binding.groupId && !this.projectById(binding.groupId)) return undefined;
        return { version: current.version, characters: current.characters, creationGroups: current.creationGroups,
          worldbookEntries: current.worldbookEntries, bindings: [...current.bindings, binding], invocations: current.invocations };
      });
      if (!saved) return false;
      if (!this.canModifyHistory() || this.deletingSessions) {
        // A migration or deletion started while Studio was saving. Leave its history snapshot alone.
        await this.saveStudioSnapshot((current: CharacterStudioSnapshot): CharacterStudioSnapshot => ({
          version: current.version, characters: current.characters, creationGroups: current.creationGroups,
          worldbookEntries: current.worldbookEntries, invocations: current.invocations,
          bindings: current.bindings.filter((link: SessionCreationBinding): boolean => link.sessionId !== session.id),
        }));
        return false;
      }
      if (this.history.activeId !== from) {
        this.history = upsertConversation(this.history, session, false);
        await this.save();
        return true;
      }
      this.activate(session.id, '', session);
      this.jumpToNewestMessages();
      return true;
    } finally {
      this.openingStudioSession = false;
    }
  }

  private async openCharacterSession(card: CharacterCard): Promise<boolean> {
    let existingSessionId: string | undefined = undefined;
    for (let i = 0; i < this.studioSnapshot.bindings.length; i++) {
      const b = this.studioSnapshot.bindings[i];
      if (b.mode === 'character_chat' && b.characterId === card.id && this.session(b.sessionId)) {
        existingSessionId = b.sessionId;
        break;
      }
    }
    if (existingSessionId) {
      this.activate(existingSessionId);
      return true;
    }
    let session = createConversation();
    session.title = card.name;
    session = setConversationAutoCompact(session, true);
    const greeting = card.openingGreeting.trim();
    if (greeting.length > 0) {
      const greetMsg = createConversationMessage('assistant', greeting, '', Date.now(), 'done', '');
      session = appendBranch(session, null, [greetMsg], Date.now(), false);
    }
    const newBinding: SessionCreationBinding = {
      sessionId: session.id,
      mode: 'character_chat',
      characterId: card.id,
      createdAt: Date.now(),
    };
    return this.openBoundSession(session, newBinding);
  }

  private async clearCharacterChatHistory(card: CharacterCard): Promise<void> {
    const existingIds: string[] = [];
    for (let i = 0; i < this.studioSnapshot.bindings.length; i++) {
      const b = this.studioSnapshot.bindings[i];
      if (b.mode === 'character_chat' && b.characterId === card.id) {
        existingIds.push(b.sessionId);
      }
    }
    if (existingIds.length > 0) {
      await this.removeConversations(existingIds, false);
    }
    if (!await this.openCharacterSession(card)) return;
    this.toast(this.label(`已重置与「${card.name}」的单聊记录`, `Reset chat with ${card.name}`));
  }

  private async startNewCreationSession(group: CreationGroup): Promise<boolean> {
    let session = createConversation();
    session.title = `${group.name} · 新章节`;
    if (this.settings.autoCompactEnabled) {
      session = setConversationAutoCompact(session, true);
    }
    const newBinding: SessionCreationBinding = {
      sessionId: session.id,
      mode: 'creation_session',
      groupId: group.id,
      createdAt: Date.now(),
    };
    if (!await this.openBoundSession(session, newBinding)) return false;
    if (this.expandedProjectIds.indexOf(group.id) < 0) {
      this.expandedProjectIds = [...this.expandedProjectIds, group.id];
    }
    return true;
  }

  private insertCharacterMention(card: CharacterCard): void {
    const mention = `@${card.name} `;
    const cur = this.draft;
    if (cur.length === 0 || cur.endsWith(' ') || cur.endsWith('\n')) {
      this.draft = cur + mention;
    } else {
      this.draft = cur + ' ' + mention;
    }
    this.scheduleDraftSave(false);
  }

  private async exportStudioBackup(): Promise<void> {
    if (this.backupBusy) return;
    this.backupBusy = true;
    try {
      await this.studioWrites;
      if (this.studioReadError) throw new Error(this.label('请先重试读取工作室', 'Retry loading Studio first'));
      const snapshot = this.studioSnapshot;
      const avatars = await this.studioStorage.collectAvatars(this.host(), snapshot.characters);
      const json = exportAllStudioDataJson(snapshot, avatars, this.history.sessions);
      const stamp = new Date().toISOString().slice(0, 10);
      const saved = await this.studioStorage.exportJsonToPicker(
        this.host(),
        json,
        `nuwa-studio-backup-${stamp}.json`,
      );
      if (saved) {
        this.toast(this.label(
          `已导出 ${this.studioSnapshot.characters.length} 个角色、${this.studioSnapshot.creationGroups.length} 个项目`,
          'Character & project backup exported',
        ));
      }
    } catch (err) {
      this.toast((err as Error).message || this.label('导出角色与项目备份失败', 'Studio backup export failed'));
    } finally {
      this.backupBusy = false;
    }
  }

  private async exportProjectPackage(group: CreationGroup): Promise<void> {
    try {
      const cast = this.projectCast(group);
      const lore = this.studioSnapshot.worldbookEntries.filter((w: WorldbookEntry): boolean => w.groupId === group.id);
      const avatars = await this.studioStorage.collectAvatars(this.host(), cast);
      const json = exportProjectPackageJson(group, cast, lore, avatars);
      const safeName = group.name.replace(/[^\u4e00-\u9fa5A-Za-z0-9_-]/g, '_').slice(0, 32) || 'project';
      const saved = await this.studioStorage.exportJsonToPicker(this.host(), json, `nuwa-project-${safeName}.json`);
      if (saved) {
        this.toast(this.label(`已导出创作项目「${group.name}」`, `Exported project ${group.name}`));
      }
    } catch (err) {
      this.toast((err as Error).message || this.label('导出项目包失败', 'Project export failed'));
    }
  }

  private async importProjectOrWorldbookPicker(targetGroupId?: string): Promise<void> {
    try {
      const context = this.host();
      const docPicker = new picker.DocumentViewPicker(context);
      const opts = new picker.DocumentSelectOptions();
      opts.maxSelectNumber = 1;
      opts.fileSuffixFilters = ['.json'];
      const uris = await docPicker.select(opts);
      if (!uris || uris.length === 0) return;
      const bytes = await this.studioStorage.readFileBytesFromUri(uris[0], MAX_STUDIO_BACKUP_BYTES);
      if (!bytes) {
        this.toast(this.label('无法读取所选 JSON 文件', 'Unable to read JSON file'));
        return;
      }
      const decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
      const text = decoder.decodeToString(bytes);
      const payload = importProjectOrWorldbookJson(text, targetGroupId);
      if (!payload) {
        this.toast(this.label('未能识别为有效的世界书或创作项目 JSON', 'Unrecognized worldbook/project JSON'));
        return;
      }
      if (!await this.restoreStudioPayload(payload, targetGroupId)) return;
      this.toast(this.label(
        `导入成功：${payload.characters.length} 个角色，${payload.worldbook.length} 条世界书`,
        `Imported ${payload.characters.length} characters and ${payload.worldbook.length} lore entries`,
      ));
    } catch (err) {
      this.toast((err as Error).message || this.label('导入失败', 'Import failed'));
    }
  }

  private saveCharacterAvatarBytes(bytes: Uint8Array, ext: string): Promise<string> {
    return this.studioStorage.saveAvatarBytes(this.host(), bytes, ext);
  }

  private async saveCharacterAvatarFromUri(uri: string): Promise<string | undefined> {
    const bytes = await this.studioStorage.readFileBytesFromUri(uri, 8 * 1024 * 1024);
    if (!bytes) return undefined;
    const lower = uri.toLowerCase();
    const ext = lower.endsWith('.jpg') || lower.endsWith('.jpeg') ? 'jpg' : (lower.endsWith('.webp') ? 'webp' : 'png');
    return this.studioStorage.saveAvatarBytes(this.host(), bytes, ext);
  }

  private async importCharacterCardFromUri(uri: string, fileName: string): Promise<ImportedCharacterDraft | undefined> {
    const bytes = await this.studioStorage.readFileBytesFromUri(uri, 24 * 1024 * 1024);
    if (!bytes || bytes.length === 0) {
      throw new Error(this.label('无法读取所选文件', 'Unable to read file'));
    }
    // Tier 1: Lossless binary/JSON card metadata parser (PNG tEXt/iTXt/zTXt, CHARX ZIP V3, SillyTavern JSON)
    if (isPngBytes(bytes)) {
      const pngDraft = await parsePngCardBytes(bytes);
      if (pngDraft) return pngDraft;
    } else if (isZipBytes(bytes) || fileName.toLowerCase().endsWith('.charx')) {
      const charxDraft = await parseCharxBytes(bytes);
      if (charxDraft) return charxDraft;
    } else if (fileName.toLowerCase().endsWith('.json') || bytes[0] === 0x7b || bytes[0] === 0x5b || bytes[0] === 0xef) {
      const decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
      const text = decoder.decodeToString(bytes);
      const jsonDraft = parseCharacterCardJson(text);
      if (jsonDraft) return jsonDraft;
    }

    // Tier 2: AI Vision OCR/Understanding fallback for regular character sheet images
    const lower = fileName.toLowerCase();
    const isLikelyImage = isPngBytes(bytes) ||
      (bytes.length >= 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) ||
      lower.endsWith('.jpg') || lower.endsWith('.jpeg') || lower.endsWith('.webp') || lower.endsWith('.png');
    if (!isLikelyImage) {
      throw new Error(this.label('未检测到有效的角色卡数据', 'No valid character card metadata found'));
    }
    const baseCfg = this.requestConfig();
    if (!baseCfg.accountToken && (!baseCfg.baseUrl || !baseCfg.model ||
      (!baseCfg.apiKey && !allowsKeylessNativeApi(baseCfg.baseUrl, baseCfg.protocol ?? 'openai')))) {
      throw new Error(this.label('该图片不含内置角色卡元数据，需先配置模型 API 才能启用 AI 识图提取',
        'Image has no embedded card metadata; configure an API model for AI Vision extraction'));
    }
    const mime = isPngBytes(bytes) ? 'image/png' : (lower.endsWith('.webp') ? 'image/webp' : 'image/jpeg');
    const b64Helper = new util.Base64Helper();
    const b64 = b64Helper.encodeToStringSync(bytes);
    const dataUrl = `data:${mime};base64,${b64}`;
    const prompts = buildVisionExtractionPrompts();
    const visionCfg: NativeChatConfig = {
      baseUrl: baseCfg.baseUrl,
      apiKey: baseCfg.apiKey,
      model: baseCfg.model,
      protocol: baseCfg.protocol,
      accountToken: baseCfg.accountToken,
      system: prompts.system,
      thinking: false,
      search: false,
      omitExtended: true,
    };
    const fileRef: NativeChatFileRef = {
      serverId: '',
      isImage: true,
      dataUrl,
      name: fileName,
    };
    const msg: NativeChatMessage = {
      role: 'user',
      content: prompts.user,
      files: [fileRef],
    };
    const client = new NativeChatClient();
    let collected = '';
    await client.send(visionCfg, [msg], (delta: string, _reasoning: string): void => {
      collected += delta;
    });
    const aiDraft = parseAiVisionCardJson(collected);
    if (!aiDraft) {
      throw new Error(this.label('AI 识图未能提取到结构化角色设定', 'AI Vision could not extract structured character fields'));
    }
    return {
      name: aiDraft.name,
      aliases: aiDraft.aliases,
      persona: aiDraft.persona,
      openingGreeting: aiDraft.openingGreeting,
      alternateGreetings: aiDraft.alternateGreetings,
      embeddedWorldbook: aiDraft.embeddedWorldbook,
      worldbookName: aiDraft.worldbookName,
      creatorNotes: aiDraft.creatorNotes,
      avatarImageBytes: bytes,
      avatarExt: mime === 'image/png' ? 'png' : (mime === 'image/webp' ? 'webp' : 'jpg'),
      sourceKind: 'AI 识图提取',
    };
  }

  private async tryImportStudioFileFromUri(uri: string): Promise<boolean> {
    const lower = uri.toLowerCase();
    const looksJson = lower.endsWith('.json');
    const looksCard = lower.endsWith('.png') || lower.endsWith('.charx');
    if (!looksJson && !looksCard) return false;
    const bytes = await this.studioStorage.readFileBytesFromUri(uri, looksJson ? MAX_STUDIO_BACKUP_BYTES : 24 * 1024 * 1024);
    if (!bytes || bytes.length === 0) return false;
    if (looksJson) {
      const decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
      const text = decoder.decodeToString(bytes);
      const payload = importProjectOrWorldbookJson(text);
      if (!payload) return false;
      if (!await this.restoreStudioPayload(payload)) throw new Error(this.label('工作室未保存，请重试', 'Retry saving Studio'));
      this.toast(this.label(
        `已恢复角色与项目备份：${payload.characters.length} 个角色，${payload.groups.length + (payload.group ? 1 : 0)} 个项目，${payload.worldbook.length} 条世界书`,
        `Restored Studio backup (${payload.characters.length} characters, ${payload.worldbook.length} lore)`,
      ));
      return true;
    }
    const draft = isPngBytes(bytes)
      ? await parsePngCardBytes(bytes)
      : (isZipBytes(bytes) ? await parseCharxBytes(bytes) : undefined);
    if (!draft) return false;
    const now = Date.now();
    const cid = generateStudioId();
    const avatarPath = draft.avatarImageBytes && draft.avatarImageBytes.length > 0
      ? await this.saveCharacterAvatarBytes(draft.avatarImageBytes, draft.avatarExt)
      : undefined;
    const card: CharacterCard = {
      id: cid,
      name: draft.name,
      aliases: draft.aliases,
      avatarPreset: 'ink_sword',
      avatarUri: avatarPath,
      personality: '',
      persona: draft.persona,
      openingGreeting: draft.openingGreeting,
      memories: [],
      createdAt: now,
      updatedAt: now,
    };
    if (!await this.saveCharacterWithLore(card, draft.worldbookName || `${draft.name} · 角色世界书`,
      draft.embeddedWorldbook, draft.creatorNotes.slice(0, 240))) {
      if (avatarPath) await fileIo.unlink(avatarPath).catch(() => {});
      throw new Error(this.label('角色卡未保存，请重试', 'Retry saving the character card'));
    }
    this.toast(this.label(`已导入角色卡「${card.name}」`, `Imported character card ${card.name}`));
    return true;
  }

  // Only complete pairs can establish character facts or trigger local lore.
  // Imported replies may predate stopReason, but still carry a final status.
  private completedStudioHistory(session: NativeConversation, path: NativeConversationMessage[],
    maxRounds: number): NativeConversationMessage[] {
    const tail: NativeConversationMessage[] = [];
    for (let i = path.length - 1; i > 0 && tail.length < maxRounds * 2; i--) {
      const question = path[i - 1];
      const answer = path[i];
      if (question.role !== 'user' || answer.role !== 'assistant' || answer.status !== 'done' ||
        question.failure || answer.failure || (question.status && question.status !== 'done') ||
        (answer.stopReason && answer.stopReason !== 'end_turn') || !question.content.trim() ||
        !answer.content.trim() || nativeArchivedReplyTemplate(session, answer.id) !== undefined) continue;
      tail.unshift(question, answer);
      i--;
    }
    return tail;
  }

  private async extractCharacterMemoriesFromSession(card: CharacterCard, sessionId?: string): Promise<number> {
    const sid = sessionId ?? this.history.activeId;
    if (!sid) return 0;
    const session = this.session(sid);
    if (!session) return 0;
    const path = visibleMessages(session);
    const tail = this.completedStudioHistory(session, path, 5);
    const lines: string[] = [];
    for (let i = 0; i < tail.length; i++) {
      const m = tail[i];
      if (!m.content.trim()) continue;
      lines.push(`${m.role === 'user' ? '用户' : card.name}：${m.content.trim().slice(0, 1200)}`);
    }
    if (lines.length < 2) return 0;
    const latestCard = this.characterById(card.id) ?? card;
    const existingWindow = latestCard.memories.slice(0, 24);
    const prompts = buildMemoryExtractionPrompts(latestCard, existingWindow, lines.join('\n\n'));

    const configs: NativeChatConfig[] = [];
    const freeSecret = this.activeRankAISecret();
    if (freeSecret.length > 0) {
      configs.push({
        baseUrl: RANKAI_BASE_URL,
        model: RANKAI_MODEL,
        apiKey: freeSecret,
        protocol: 'openai',
        thinking: false,
        openAIIncludeThinking: false,
        search: false,
        accountToken: '',
        system: prompts.system,
        omitExtended: true,
      });
    }
    const activeCfg = this.requestConfig();
    if (activeCfg.accountToken || (activeCfg.baseUrl && activeCfg.model &&
      (activeCfg.apiKey || allowsKeylessNativeApi(activeCfg.baseUrl, activeCfg.protocol ?? 'openai')))) {
      configs.push({
        baseUrl: activeCfg.baseUrl,
        apiKey: activeCfg.apiKey,
        model: activeCfg.model,
        protocol: activeCfg.protocol,
        accountToken: activeCfg.accountToken,
        thinking: false,
        search: false,
        system: prompts.system,
        omitExtended: true,
      });
    }
    const sourceMessageId = path[path.length - 1]?.id;
    const originalCard = JSON.stringify(latestCard);
    const binding = this.settings.attachmentBinding;
    const previous = this.memoryExtractions.get(card.id);
    const job: NativeMemoryExtraction = { sessionId: sid, client: new NativeChatClient() };
    this.memoryExtractions.set(card.id, job);
    previous?.client.cancel();
    const currentJob = (): boolean => {
      const current = this.session(sid);
      if (this.memoryExtractions.get(card.id) !== job || !current || this.deletingSessionIds.has(sid) ||
        binding !== this.settings.attachmentBinding) return false;
      const visible = visibleMessages(current);
      const latest = this.characterById(card.id);
      return !!latest && visible[visible.length - 1]?.id === sourceMessageId &&
        JSON.stringify(latest) === originalCard;
    };
    try {
      let rawOutput = '';
      for (const config of configs) {
        if (!currentJob()) return 0;
        let buf = '';
        try {
          const result = await job.client.send(config, [{ role: 'user', content: prompts.user }], (delta: string): void => {
            buf += delta;
          });
          if (result.stopReason !== 'end_turn' || !buf.trim()) return 0;
          rawOutput = buf;
          break;
        } catch (error) {
          if (buf || (error instanceof NativeModelError && error.receivedContent)) return 0;
          // Only failures before model output may use the next configured service.
        }
      }
      if (!rawOutput || !currentJob()) return 0;
      const mutations = parseMemoryMutationsJson(rawOutput, latestCard.id, existingWindow, sid);
      if (!mutations.length) return 0;
      const saved = await this.saveStudioSnapshot((current: CharacterStudioSnapshot): CharacterStudioSnapshot | undefined => {
        if (!currentJob()) return undefined;
        let next = current;
        for (const mutation of mutations) next = upsertMemoryInSnapshot(next, mutation);
        return next;
      });
      return saved ? mutations.length : 0;
    } finally {
      if (this.memoryExtractions.get(card.id) === job) this.memoryExtractions.delete(card.id);
    }
  }

  private characterLiveSearchStatus(message: NativeConversationMessage): string {
    const timeline = message.toolTimeline;
    if (!timeline || timeline.steps.length === 0) return '';
    for (let i = timeline.steps.length - 1; i >= 0; i--) {
      const step = timeline.steps[i];
      if (step.status !== 'wip') continue;
      if (step.kind === 'search') {
        const q = step.queries && step.queries.length > 0 ? step.queries[0].trim() : '';
        return q.length > 0 ? `正在搜索「${q.slice(0, 18)}」` : '正在联网搜索…';
      }
      if (step.kind === 'read_link') {
        return '正在查阅网页…';
      }
    }
    return '';
  }

  private async runCreationDirectorTurn(
    context: common.UIAbilityContext,
    baseConfig: NativeChatConfig,
    session: NativeConversation,
    reply: NativeReply,
    group: CreationGroup,
  ): Promise<void> {
    if (reply.stopped) return;
    const current = this.session(session.id) ?? session;
    const requireCurrentStage = (): void => {
      const latest = this.session(session.id);
      const messages = latest ? visibleMessages(latest) : [];
      if (messages[messages.length - 1]?.id !== reply.message.id ||
        reply.attachmentBinding !== this.settings.attachmentBinding) {
        throw new Error(this.label('会话或账号已切换，请重试', 'Chat or account changed. Please retry.'));
      }
    };
    const path = visibleMessages(current);
    const promptMsg = path.length >= 2 ? path[path.length - 2] : undefined;
    const promptText = promptMsg?.content ?? '';
    const recentLines: string[] = [];
    const previousTurns = this.completedStudioHistory(current, path.slice(0, -2), 3);
    for (const message of previousTurns) recentLines.push(message.content.trim().slice(0, 400));
    if (promptText.trim()) recentLines.push(promptText.trim().slice(0, 400));
    const recentText = recentLines.join('\n');
    const cast = this.projectCast(group);
    const groupLore = this.studioSnapshot.worldbookEntries.filter((w: WorldbookEntry): boolean => w.groupId === group.id);
    const directorRetrieval = retrieveLocalKnowledge(promptText, recentText, groupLore, undefined, 3200);
    const directorSystem = buildCreationDirectorSystemPrompt(baseConfig.system ?? '', group, cast, directorRetrieval.pinnedLore);
    const directorPrefix = buildDirectorTurnKnowledgePrefix(directorRetrieval);

    const pass1Config: NativeChatConfig = {
      baseUrl: baseConfig.baseUrl,
      apiKey: baseConfig.apiKey,
      model: baseConfig.model,
      protocol: baseConfig.protocol,
      accountToken: baseConfig.accountToken,
      system: directorSystem,
      thinking: baseConfig.thinking,
      search: baseConfig.search,
      omitExtended: baseConfig.omitExtended,
      requestTitle: baseConfig.requestTitle,
      prefill: baseConfig.prefill,
      openAIFileBlockStyle: getNativeOpenAIFileCapability(baseConfig.baseUrl) === 'openai-nested' ? 'openai-nested' : 'deepseek-flat',
    };

    if (directorPrefix.length > 0) {
      this.studioActiveTurnPrefix.set(reply.message.id, directorPrefix);
    }

    // A closed call tag can still be followed by an error or a second call.
    // Wait for a successful director response before starting any character.
    await this.loadRejectedHistoryImages(context, reply.attachmentBinding);
    if (reply.stopped) return;
    let pass1Messages: NativeChatMessage[];
    try {
      const prepared = await this.prepareReplyAttachmentMap(context, current, pass1Config, reply);
      if (reply.stopped) return;
      pass1Messages = this.prepareRequestMessages(current, pass1Config, reply, prepared,
        this.historyImageRejections(reply.attachmentBinding), MAX_NATIVE_REQUEST_IMAGES);
    } catch (cause) {
      const detail = cause instanceof Error ? cause.message : '';
      if (!reply.stopped && !reply.message.failure) reply.message.failure = { kind: 'upload', detail: detail.slice(0, 512) };
      throw new Error(detail);
    }
    reply.message.creationStage = 'director';
    let rawPass1 = baseConfig.prefill?.text ?? '';
    const outcome = await reply.client.send(pass1Config, pass1Messages, (delta: string, reasoning: string): void => {
      if (reply.stopped) return;
      rawPass1 += delta;
      reply.message.reasoning += reasoning;
      reply.message.content = visibleDirectorStreamPrefix(rawPass1);
      if (reply.message.content !== rawPass1) reply.message.canPrefill = false;
      this.paintLiveReplies();
    });
    if (reply.stopped) return;
    this.applyReplyOutcome(reply, outcome, baseConfig.prefill?.blocks ?? []);
    if (reply.message.content !== rawPass1) reply.message.canPrefill = false;
    if (outcome.stopReason !== 'end_turn') return;
    const parsedCalls = extractCharacterCalls(rawPass1);
    const starts = rawPass1.match(/<call_character\b/gi)?.length ?? 0;
    const ends = rawPass1.match(/<\/call_character>/gi)?.length ?? 0;
    if (starts !== ends || parsedCalls.calls.length !== starts) {
      throw new Error(this.label('角色调用内容不完整，请重试', 'Incomplete character call. Please retry.'));
    }
    if (parsedCalls.calls.length === 0) {
      reply.message.content = visibleDirectorStreamPrefix(rawPass1).trim() || reply.message.content;
      this.paintLiveReplies();
      return;
    }

    // Stage 2: Execute each isolated Character Dialogue API call with strict Information Fog
    reply.message.creationStage = 'character';
    reply.message.canPrefill = false;
    const responseBlocks: string[] = [];
    for (let idx = 0; idx < parsedCalls.calls.length && !reply.stopped; idx++) {
      requireCurrentStage();
      const call = parsedCalls.calls[idx];
      const targetChar = matchCharacterInCast(call.characterName, cast);
      if (!targetChar) {
        throw new Error(this.label('未找到导演指定的角色，请检查项目角色后重试', 'Unknown character. Check the project cast and retry.'));
      }
      const charRetrieval = retrieveLocalKnowledge(
        `${call.promptToCharacter}\n${call.injectedKnowledge}`,
        recentText,
        groupLore,
        targetChar,
        2400,
      );
      const charSystem = buildCharacterSystemPrompt(
        targetChar,
        group,
        charRetrieval.pinnedLore,
        charRetrieval.pinnedMemories,
        true,
        charRetrieval.activeStateMemories,
        call.promptToCharacter,
        false,
      );
      const charUserPrefix = buildDynamicCharacterKnowledgePrefix(charRetrieval, call.injectedKnowledge);
      const charUserPrompt = charUserPrefix.length > 0
        ? `${charUserPrefix}\n\n${call.promptToCharacter}`
        : call.promptToCharacter;

      const invId = generateStudioId();
      const startedAt = Date.now();
      const matchedLoreTitles = retrievalMatchedLoreTitles(charRetrieval);
      const recalledMemCount = charRetrieval.pinnedMemories.length + charRetrieval.activeStateMemories.length + charRetrieval.recalledMemories.length;
      const streamingRec: CharacterInvocationRecord = {
        id: invId,
        sessionId: session.id,
        assistantMessageId: reply.message.id,
        characterId: targetChar.id,
        characterName: targetChar.name,
        avatarPreset: targetChar.avatarPreset,
        avatarUri: targetChar.avatarUri,
        injectedKnowledge: call.injectedKnowledge,
        promptToCharacter: call.promptToCharacter,
        characterReply: '',
        recalledMemoriesUsed: recalledMemCount,
        triggeredLoreTitles: matchedLoreTitles,
        status: 'streaming',
        seqOrder: idx,
        createdAt: startedAt,
      };
      this.liveInvocations = [...this.liveInvocations, streamingRec];

      const charCfg: NativeChatConfig = {
        baseUrl: baseConfig.baseUrl,
        apiKey: baseConfig.apiKey,
        model: baseConfig.model,
        protocol: baseConfig.protocol,
        accountToken: baseConfig.accountToken,
        system: charSystem,
        thinking: false,
        search: false,
        omitExtended: true,
      };
      let charOut = '';
      let charFailed = false;
      try {
        const characterOutcome = await reply.client.send(charCfg, [{ role: 'user', content: charUserPrompt }], (delta: string): void => {
          if (!reply.stopped) charOut += delta;
        });
        if (!reply.stopped && characterOutcome.usage) {
          reply.message.usage = mergeNativeRequestUsage(reply.message.usage, characterOutcome.usage,
            reply.requestRevision ?? 0, false);
        }
        if (!reply.stopped && (characterOutcome.stopReason !== 'end_turn' || !charOut.trim())) {
          charFailed = true;
          charOut = '[角色调用未完整返回]';
        }
      } catch (e) {
        charFailed = true;
        charOut = '[角色调用失败：网络异常]';
      } finally {
        this.liveInvocations = this.liveInvocations.filter((item: CharacterInvocationRecord): boolean => item.id !== invId);
      }
      if (reply.stopped) return;
      requireCurrentStage();
      const doneRec: CharacterInvocationRecord = {
        id: invId,
        sessionId: session.id,
        assistantMessageId: reply.message.id,
        characterId: targetChar.id,
        characterName: targetChar.name,
        avatarPreset: targetChar.avatarPreset,
        avatarUri: targetChar.avatarUri,
        injectedKnowledge: call.injectedKnowledge,
        promptToCharacter: call.promptToCharacter,
        characterReply: charOut.trim(),
        recalledMemoriesUsed: recalledMemCount,
        triggeredLoreTitles: matchedLoreTitles,
        status: charFailed ? 'error' : 'done',
        elapsedMs: Date.now() - startedAt,
        seqOrder: idx,
        createdAt: startedAt,
      };
      const recorded = await this.upsertInvocationRecord(doneRec, reply);
      if (reply.stopped) return;
      if (!recorded) throw new Error(this.label('角色调用记录未保存，请重试', 'Could not save the character call. Please retry.'));
      if (charFailed) throw new Error(this.label('角色调用未完成，已停止合成', 'Character call failed. Synthesis stopped.'));
      responseBlocks.push(`<character_response name="${targetChar.name}">\n${charOut.trim()}\n</character_response>`);
    }

    if (reply.stopped || responseBlocks.length === 0) return;

    requireCurrentStage();
    // Stage 3: Final Narrative Synthesis Pass using character_response blocks
    reply.message.content = parsedCalls.preText ? `${parsedCalls.preText}\n\n` : '';
    this.paintLiveReplies();
    const synthesisMessages: NativeChatMessage[] = [
      ...pass1Messages,
      { role: 'assistant', content: rawPass1 },
      {
        role: 'user',
        content: `系统已收到上述角色的独立反馈：\n\n${responseBlocks.join('\n\n')}\n\n请立刻基于这些真实角色表现，融合场景与叙事节奏，直接输出最终正文（严禁再次输出 <call_character> 标签）。`,
      },
    ];
    reply.message.creationStage = 'synthesis';
    reply.usageBeforeRequest = reply.message.usage;
    reply.reportedInput = undefined;
    if (reply.compactionBatch) {
      void recordNativeFeedbackLog(context, 'info', 'context', 'Synthesis request',
        `batch=${reply.compactionBatch} ${nativeRequestDiagnostics(synthesisMessages)}`);
    }
    pass1Config.prefill = undefined;
    let hasSynthesisText = false;
    const synthesis = await reply.client.send(pass1Config, synthesisMessages, (delta: string, reasoning: string): void => {
      if (reply.stopped) return;
      if (delta.trim()) hasSynthesisText = true;
      reply.message.content += delta;
      reply.message.reasoning += reasoning;
      this.paintLiveReplies();
      this.scheduleStreamCheckpoint(context);
    });
    if (!reply.stopped) {
      this.applyReplyOutcome(reply, synthesis, []);
      reply.message.canPrefill = false;
      if (!hasSynthesisText && synthesis.stopReason !== 'refusal') {
        throw new Error(this.label('未收到合成正文，请重试', 'No synthesis text received. Please retry.'));
      }
    }
  }

  private requestConfig(): NativeChatConfig {
    if (this.isUsingRankAIFree()) {
      return {
        baseUrl: RANKAI_BASE_URL, model: RANKAI_MODEL, apiKey: this.activeRankAISecret(),
        protocol: 'openai', thinking: this.settings.thinking, search: this.settings.search,
        accountToken: '',
      };
    }
    return {
      baseUrl: this.settings.baseUrl.trim(), model: this.settings.model.trim(), apiKey: this.settings.apiKey.trim(),
      protocol: this.settings.protocol, thinking: this.settings.thinking, search: this.settings.search,
      accountToken: this.accountToken(),
    };
  }

  private pasteComposerAttachments(selection: TextRange): boolean {
    if (!this.authenticated() || !this.canReceiveFileDrop() || !hasNativeClipboardAttachments()) return false;
    void this.acceptDraftFiles(undefined, selection);
    return true;
  }

  private attachmentValidationMessage(error: NativeAttachmentValidationError): string {
    switch (error.kind) {
      case 'format':
        return this.label('上传的文件包含暂未支持的文件格式，请转换文件格式后重试。支持 PDF、DOC、XLSX、PPT、图片、文本、代码等。',
          'The selected files include unsupported formats. Please convert them and try again. Supported: ' +
          'PDF, DOC, XLSX, PPT, images, text, code, and more.');
      case 'vision':
        return this.label('图片处理后仍超过 RankAI 单图识别上限 20 MiB，请缩小后重试。',
          'Processed image exceeds the 20 MiB RankAI vision limit. Resize it and retry.');
      case 'size':
        return this.label(`单个文件大小超过限制（${error.limit} MiB），请调整后重试`,
          `File exceeds the size limit (${error.limit} MiB). Please adjust and try again.`);
      case 'count':
        return this.label(`上传文件最多支持 ${error.limit} 个`, `You can upload up to ${error.limit} files`);
      case 'unreadable':
        return this.label('无法读取此附件，请重新选择。', 'Unable to read this attachment. Please select it again.');
    }
  }

  private async acceptDraftFiles(drop?: DragEvent, pasteSelection?: TextRange): Promise<void> {
    if (this.attachmentIntakeDraftId !== null || !this.canModifyHistory() ||
      (!drop && (!this.authenticated() || this.session()?.unreadable))) {
      drop?.setResult(DragResult.DRAG_FAILED);
      return;
    }
    const id = this.history.activeId ?? '';
    const context = this.host();
    const binding = this.settings.attachmentBinding;
    const originalDraft = this.draft;
    let clipboard: NativeClipboardAttachments | undefined;
    this.attachmentIntakeDraftId = id;
    try {
      if (pasteSelection) {
        clipboard = await readNativeAttachmentClipboard(context.abilityInfo.bundleName);
        if (!clipboard.uris.length && !clipboard.pixelMaps.length) {
          if (clipboard.plainText && this.canModifyHistory() && this.authenticated() &&
            (this.history.activeId ?? '') === id && this.draft === originalDraft) {
            this.insertComposerText(clipboard.plainText, pasteSelection);
          }
          return;
        }
      }
      const uris = drop ? await readNativeAttachmentDrop(drop, context.abilityInfo.bundleName) : undefined;
      const archive = uris ? nativeBackupDropUri(uris) : undefined;
      if (archive && drop) {
        const imported = await this.importChatHistory(false, archive);
        drop.setResult(imported ? DragResult.DRAG_SUCCESSFUL : DragResult.DRAG_FAILED);
        return;
      }
      if (!this.authenticated() || this.session(id)?.unreadable) {
        drop?.setResult(DragResult.DRAG_FAILED);
        return;
      }
      const config = this.requestConfig();
      const geminiMode = !config.accountToken && config.protocol === 'gemini';
      const openAIMode = !config.accountToken && (config.protocol === 'openai' || !config.protocol);
      const existingCount = this.draftItems(id).length;
      let items: NativeAttachment[];
      if (clipboard) {
        items = await this.attachments.importClipboard(context, clipboard, existingCount, config);
      } else if (uris) {
        items = await this.attachments.importUris(context, uris, existingCount, config);
      } else {
        items = await this.attachments.pick(context, existingCount, config);
      }
      if (!this.canModifyHistory() || !this.authenticated() ||
        this.settings.attachmentBinding !== binding || (id && !this.session(id))) {
        await Promise.all(items.map((file: NativeAttachment): Promise<void> => this.attachments.remove(context, file).catch(() => {})));
        drop?.setResult(DragResult.DRAG_FAILED);
        return;
      }
      const openAICap = openAIMode ? getNativeOpenAIFileCapability(config.baseUrl) : 'unknown';
      if (openAIMode && openAICap === 'unsupported' && items.length > 0) {
        const unsupportedDocs = items.filter((file: NativeAttachment): boolean =>
          !file.isImage && !canInlineNativeTextFile(file.name, file.size));
        if (unsupportedDocs.length > 0) {
          await Promise.all(unsupportedDocs.map((file: NativeAttachment): Promise<void> => this.attachments.remove(context, file).catch(() => {})));
          items = items.filter((file: NativeAttachment): boolean =>
            file.isImage || canInlineNativeTextFile(file.name, file.size));
          this.toast(this.label(
            '当前接口暂不支持文件上传解析，仅支持图片及 200KB 以内纯文本/代码文件，或切换为支持 Files API 的接口',
            'This endpoint does not support file uploads. Only images and plain text/code files <= 200KB are supported here.'
          ));
        }
      }
      if (!items.length) {
        if (drop) {
          drop.setResult(DragResult.DRAG_FAILED);
          if (!openAIMode) {
            this.toast(this.label('拖入的内容中没有可用附件', 'No usable files were dropped'));
          }
        }
        return;
      }
      const drafts: NativeDraftAttachment[] = [];
      const toUpload: NativeAttachment[] = [];
      for (const item of items) {
        const localReady = geminiMode ||
          (openAIMode && (openAICap === 'unsupported' || (openAICap === 'unknown' && item.isImage)));
        drafts.push({ item, state: localReady ? 'ready' : 'uploading', error: '' });
        if (!localReady) {
          toUpload.push(item);
        }
      }
      this.updateDraftItems(id, [...this.draftItems(id), ...drafts]);
      toUpload.forEach((item: NativeAttachment) => { void this.uploadDraftFile(id, item); });
      drop?.setResult(DragResult.DRAG_SUCCESSFUL);
    } catch (error) {
      drop?.setResult(DragResult.DRAG_FAILED);
      this.toast(error instanceof NativeAttachmentValidationError ? this.attachmentValidationMessage(error) :
        (error as Error).message || this.label('添加附件失败', 'Unable to add attachments'));
    } finally {
      this.attachmentIntakeDraftId = null;
      if (clipboard) await releaseNativeAttachmentClipboard(clipboard);
    }
  }

  private canReceiveFileDrop(): boolean {
    return this.loaded && this.attachmentIntakeDraftId === null && this.canModifyHistory() &&
      !this.settingsVisible && !this.authorizing && !this.imagePreview && !this.chatLinkUrl &&
      !this.migrationPromptVisible && !this.migrationChoice && !this.shareImportVisible;
  }

  private trackAttachmentDrag(event: DragEvent): void {
    if (!hasNativeAttachmentDropType(event)) {
      this.fileDropHint = null;
      return;
    }
    const canDrop = this.canReceiveFileDrop();
    this.fileDropHint = canDrop ? (hasNativeBackupDropType(event) ? 'history' :
      this.authenticated() ? 'attachment' : null) : null;
    event.dragBehavior = DragBehavior.COPY;
    event.setResult(canDrop ? DragResult.DROP_ENABLED : DragResult.DROP_DISABLED);
  }

  private dropAttachments(event: DragEvent): void {
    this.fileDropHint = null;
    // The TextArea also receives drops directly. An intake already started by either target owns this drop.
    if (!hasNativeAttachmentDropType(event) || this.attachmentIntakeDraftId !== null) return;
    if (!this.canReceiveFileDrop()) {
      event.setResult(DragResult.DRAG_FAILED);
      return;
    }
    event.dragBehavior = DragBehavior.COPY;
    void this.acceptDraftFiles(event);
  }

  private async uploadDraftFile(draftId: string, item: NativeAttachment): Promise<void> {
    const config = this.requestConfig();
    this.draftUploadAttempts.delete(item.id);
    if (!config.accountToken && config.protocol === 'gemini') {
      item.serverId = null;
      item.serverBinding = undefined;
      this.replaceDraftFile(draftId, item, 'ready', '');
      return;
    }
    const openAIMode = !config.accountToken && (config.protocol === 'openai' || !config.protocol);
    if (openAIMode && getNativeOpenAIFileCapability(config.baseUrl) === 'unsupported') {
      clearNativeOpenAIFileCapability(config.baseUrl);
    }
    const binding = this.settings.attachmentBinding;
    const attempt = util.generateRandomUUID(true);
    this.draftUploadAttempts.set(item.id, attempt);
    this.replaceDraftFile(draftId, item, 'uploading', '');
    const current = (): boolean => {
      if (this.draftUploadAttempts.get(item.id) !== attempt) return false;
      if (binding === this.settings.attachmentBinding) return true;
      this.replaceDraftFile(draftId, item, 'failed', this.label('渠道已切换，请重新上传', 'Endpoint changed. Retry upload.'), true);
      return false;
    };
    try {
      const serverId = await this.attachments.upload(this.host(), config, item);
      if (!current()) return;
      item.serverId = serverId;
      item.serverBinding = binding;
      this.replaceDraftFile(draftId, item, 'ready', '');
    } catch (error) {
      if (!current()) return;
      if (error instanceof NativeAttachmentValidationError) {
        const detail = this.attachmentValidationMessage(error);
        this.replaceDraftFile(draftId, item, 'failed', detail, false);
        this.toast(detail);
        return;
      }
      const failure = error instanceof NativeAttachmentUploadError ? error : undefined;
      if (openAIMode && failure?.filesEndpointUnsupported) {
        setNativeOpenAIFileCapability(config.baseUrl, 'unsupported');
        if (item.isImage || canInlineNativeTextFile(item.name, item.size)) {
          item.serverId = null;
          item.serverBinding = undefined;
          this.replaceDraftFile(draftId, item, 'ready', '');
          return;
        }
      }
      const message = failure?.filesEndpointUnsupported ? this.label('接口不支持', 'Unsupported') :
        failure?.contentRejected ? this.label('解析失败', 'Parsing failed') :
        (failure?.status ?? 0) >= 500 ? this.label('服务器繁忙', 'Server busy') : this.label('上传失败', 'Upload failed');
      this.replaceDraftFile(draftId, item, 'failed', message, failure?.retryable ?? true);
      if (this.visible &&
        this.draftItems(draftId).some((file: NativeDraftAttachment): boolean => file.item.id === item.id)) {
        if (failure?.quota) {
          this.showUploadQuota(failure.quota);
        } else {
          const toastDetail = (failure?.message || (error instanceof Error ? error.message : '')).trim();
          this.toast(toastDetail || message);
        }
      }
    } finally {
      if (this.draftUploadAttempts.get(item.id) === attempt) this.draftUploadAttempts.delete(item.id);
    }
  }

  private replaceDraftFile(draftId: string, item: NativeAttachment, state: 'uploading' | 'ready' | 'failed',
    error: string, retryable: boolean = false): void {
    const files = this.draftItems(draftId);
    if (!files.some((existing: NativeDraftAttachment): boolean => existing.item.id === item.id)) return;
    this.updateDraftItems(draftId, files.map((existing: NativeDraftAttachment): NativeDraftAttachment =>
      existing.item.id === item.id ? { item, state, error, retryable } : existing));
  }

  private removeDraftFile(item: NativeAttachment): void {
    const id = this.history.activeId ?? '';
    this.attachments.cancelUpload(item.id);
    this.updateDraftItems(id, this.draftItems(id).filter((file: NativeDraftAttachment): boolean => file.item.id !== item.id));
    this.removedDraftFiles.set(item.id, item);
    this.scheduleDraftSave(true);
  }

  private canSendDraft(): boolean {
    const session = this.session();
    return !session?.unloaded && !session?.unreadable && this.attachmentIntakeDraftId !== (this.history.activeId ?? '') &&
      !this.recognitionId && this.canModifyHistory() && (!!this.draft.trim() || this.draftFiles.length > 0) &&
      this.draftFiles.every((file: NativeDraftAttachment): boolean => file.state === 'ready');
  }

  private hasPendingInlinePhoto(): boolean {
    return this.inlineCameraOpen && this.pendingInlinePhoto !== null;
  }

  private hasComposerText(): boolean {
    return !!this.draft.trim();
  }

  private hasComposerAttachmentOrPending(): boolean {
    return this.draftFiles.length > 0 || this.hasPendingInlinePhoto();
  }

  private canTriggerComposerSend(): boolean {
    if (this.canSendDraft()) {
      return true;
    }
    const session = this.session();
    return this.hasPendingInlinePhoto() &&
      !session?.unloaded && !session?.unreadable &&
      this.attachmentIntakeDraftId !== (this.history.activeId ?? '') &&
      !this.recognitionId && this.canModifyHistory() &&
      this.draftFiles.every((file: NativeDraftAttachment): boolean => file.state === 'ready');
  }

  private openInlineCamera(): void {
    if (!this.canModifyHistory() || !this.authenticated() || this.session()?.unreadable || this.backupBusy) {
      return;
    }
    this.composerFocused = false;
    this.getUIContext().getFocusController().clearFocus();
    void inputMethod.getController().stopInputSession().catch((): void => {});
    const oldPhoto = this.pendingInlinePhoto;
    this.pendingInlinePhoto = null;
    void cleanupCapturedCameraPhoto(oldPhoto);
    this.getUIContext().animateTo({ curve: nativeSpringCurve(0.28, 0.86) }, () => {
      this.inlineCameraOpen = true;
    });
  }

  private closeInlineCamera(discardPending: boolean): void {
    const oldPhoto = discardPending ? this.pendingInlinePhoto : null;
    if (this.inlineCameraOpen || this.pendingInlinePhoto !== null) {
      this.getUIContext().animateTo({ curve: nativeSpringCurve(0.26, 0.86) }, () => {
        this.inlineCameraOpen = false;
        this.pendingInlinePhoto = null;
      });
    }
    if (oldPhoto) {
      void cleanupCapturedCameraPhoto(oldPhoto);
    }
  }

  private commitInlineCapturedPhoto(photo: NativeCapturedCameraPhoto, autoSendAfterReady: boolean): void {
    this.getUIContext().animateTo({ curve: nativeSpringCurve(0.26, 0.86) }, () => {
      this.inlineCameraOpen = false;
      this.pendingInlinePhoto = null;
    });
    void this.importCapturedCameraFile(photo.filePath, autoSendAfterReady, photo.filePath);
  }

  private async openSystemCameraFallback(useFront: boolean): Promise<void> {
    if (!this.canModifyHistory() || !this.authenticated() || this.session()?.unreadable || this.backupBusy) {
      return;
    }
    try {
      const picked = await pickSystemCameraPhotoUri(this.host(), useFront);
      if (picked && picked.uri) {
        await this.importCapturedCameraFile(picked.uri, false, picked.cleanupPath);
      }
    } catch (error) {
      this.toast((error as Error).message || this.label('拍照失败', 'Unable to capture photo'));
    }
  }

  private async importCapturedCameraFile(
    uriOrPath: string,
    autoSendAfterReady: boolean,
    cleanupPath: string
  ): Promise<void> {
    if (this.attachmentIntakeDraftId !== null || !this.canModifyHistory() ||
      !this.authenticated() || this.session()?.unreadable) {
      if (cleanupPath) {
        await fileIo.unlink(cleanupPath).catch((): void => {});
      }
      return;
    }
    const id = this.history.activeId ?? '';
    const context = this.host();
    const binding = this.settings.attachmentBinding;
    this.attachmentIntakeDraftId = id;
    let uploadedItems: NativeAttachment[] = [];
    try {
      const config = this.requestConfig();
      const geminiMode = !config.accountToken && config.protocol === 'gemini';
      const openAIMode = !config.accountToken && (config.protocol === 'openai' || !config.protocol);
      const openAICap = openAIMode ? getNativeOpenAIFileCapability(config.baseUrl) : 'unknown';
      const existingCount = this.draftItems(id).length;
      const items = await this.attachments.importUris(context, [uriOrPath], existingCount, config);
      if (!this.canModifyHistory() || !this.authenticated() ||
        this.settings.attachmentBinding !== binding || (id && !this.session(id))) {
        await Promise.all(items.map((f: NativeAttachment): Promise<void> =>
          this.attachments.remove(context, f).catch((): void => {})));
        return;
      }
      const drafts: NativeDraftAttachment[] = [];
      for (const item of items) {
        const localReady = geminiMode ||
          (openAIMode && (openAICap === 'unsupported' || (openAICap === 'unknown' && item.isImage)));
        const draftItem: NativeDraftAttachment = {
          item: item,
          state: localReady ? 'ready' : 'uploading',
          error: '',
        };
        drafts.push(draftItem);
        if (!localReady) {
          uploadedItems.push(item);
        }
      }
      const merged: NativeDraftAttachment[] = this.draftItems(id).concat(drafts);
      this.updateDraftItems(id, merged);
    } catch (error) {
      this.toast(error instanceof NativeAttachmentValidationError ? this.attachmentValidationMessage(error) :
        (error as Error).message || this.label('添加照片失败', 'Unable to attach photo'));
      autoSendAfterReady = false;
    } finally {
      this.attachmentIntakeDraftId = null;
      if (cleanupPath) {
        await fileIo.unlink(cleanupPath).catch((): void => {});
      }
    }

    if (uploadedItems.length > 0) {
      await Promise.all(uploadedItems.map((item: NativeAttachment): Promise<void> => this.uploadDraftFile(id, item)));
    }
    if (autoSendAfterReady && (this.history.activeId ?? '') === id && this.canSendDraft()) {
      this.getUIContext().animateTo({ curve: nativeSpringCurve(0.28, 0.82) }, () => {
        this.sendDraft();
      });
    }
  }

  private async prepareOpenAIInlineFallbacks(context: common.UIAbilityContext, session: NativeConversation,
    reply: NativeReply, path: NativeConversationMessage[], prepared: Map<string, NativeChatFileRef>,
    config: NativeChatConfig, allowGeminiBinary: boolean = false): Promise<void> {
    let imageBudget = 16;
    let inlineTextByteBudget = 1_500_000;
    let binaryInlineByteBudget = 24 * 1024 * 1024;
    const encodeOne = async (original: NativeAttachment): Promise<void> => {
      if (prepared.has(original.id) || reply.stopped) {
        return;
      }
      if (original.isImage && imageBudget <= 0) {
        return;
      }
      if (!original.isImage && inlineTextByteBudget <= 0 &&
        (!allowGeminiBinary || binaryInlineByteBudget <= 0)) {
        return;
      }
      let file = original;
      if (!file.local) {
        const hydrated = await hydrateImportedAttachment(context, session, file);
        if (!hydrated) return;
        if (reply.stopped || !this.updatePreparedAttachment(session.id, file.id, hydrated)) {
          await this.attachments.remove(context, hydrated).catch(() => {});
          return;
        }
        file = hydrated;
      }
      if (reply.stopped) return;
      if (file.isImage) {
        const dataUrl = await this.attachments.encodeImageDataUrl(context, file, config);
        if (dataUrl && !reply.stopped) {
          prepared.set(file.id, { serverId: '', isImage: true, dataUrl, name: file.name });
          imageBudget -= 1;
        }
      } else {
        const estimatedBytes = Math.max(0, file.size || 0);
        const allowText = estimatedBytes > 0 && estimatedBytes <= inlineTextByteBudget;
        const inlineText = allowText ? await this.attachments.readInlineText(context, file) : null;
        if (inlineText && !reply.stopped && inlineText.length <= inlineTextByteBudget) {
          prepared.set(file.id, { serverId: '', isImage: false, inlineText, name: file.name });
          inlineTextByteBudget -= Math.max(estimatedBytes, inlineText.length);
        } else if (allowGeminiBinary &&
          estimatedBytes > 0 && estimatedBytes <= binaryInlineByteBudget &&
          canInlineNativeGeminiBinaryFile(file.mimeType || attachmentMime(file.name), file.size)) {
          const dataUrl = await this.attachments.encodeBinaryDataUrl(context, file);
          if (dataUrl && !reply.stopped && dataUrl.length <= binaryInlineByteBudget) {
            prepared.set(file.id, { serverId: '', isImage: false, dataUrl, name: file.name });
            binaryInlineByteBudget -= Math.max(estimatedBytes, dataUrl.length);
          }
        }
      }
    };
    const prompt = path[path.length - 2];
    const historyFiles = this.collectActiveHistoryFiles(session, path);
    for (const item of prompt?.files ?? []) {
      if (reply.stopped) break;
      await encodeOne(item);
    }
    for (let fileIndex = historyFiles.length - 1; fileIndex >= 0 && !reply.stopped; fileIndex--) {
      if (imageBudget <= 0 && inlineTextByteBudget <= 0 && (!allowGeminiBinary || binaryInlineByteBudget <= 0)) {
        break;
      }
      await encodeOne(historyFiles[fileIndex]);
    }
  }

  private async prepareReplyAttachmentMap(context: common.UIAbilityContext, session: NativeConversation,
    config: NativeChatConfig, reply: NativeReply, forceInlineOpenAI: boolean = false): Promise<Map<string, NativeChatFileRef>> {
    const current = this.session(session.id) ?? session;
    const path = visibleMessages(current);
    const geminiMode = !config.accountToken && config.protocol === 'gemini';
    const openAIMode = !config.accountToken && (config.protocol === 'openai' || !config.protocol);
    const prepared = new Map<string, NativeChatFileRef>();
    if (reply.stopped) return prepared;
    for (const item of path[path.length - 2]?.files ?? []) {
      try {
        validateNativeAttachmentBytes(item.name, item.isImage, item.size, config);
      } catch (error) {
        throw this.attachmentRequestError(reply, item, this.attachmentValidationMessage(error as NativeAttachmentValidationError));
      }
    }
    const stopped = new Promise<void>((resolve): void => {
      reply.stopPreparing = (): void => { resolve(); };
    });
    try {
      if (geminiMode) {
        await Promise.race([this.prepareOpenAIInlineFallbacks(context, current, reply, path, prepared, config, true), stopped]);
      } else if (!openAIMode) {
        await Promise.race([this.prepareReplyFiles(context, current, config, reply, path, prepared), stopped]);
      } else {
        const cap = forceInlineOpenAI ? 'unsupported' : getNativeOpenAIFileCapability(config.baseUrl);
        if (cap === 'unsupported') {
          const prompt = path[path.length - 2];
          const unsupportedDoc = (prompt?.files ?? []).find((file: NativeAttachment): boolean =>
            !file.isImage && !canInlineNativeTextFile(file.name, file.size));
          if (unsupportedDoc) {
            throw this.attachmentRequestError(reply, unsupportedDoc, this.label(
              '当前接口暂不支持文件上传解析，请使用支持 Files API 的接口（如 DeepSeek 官方 / RankAI）或切换为 Anthropic 兼容协议',
              'This endpoint does not support file uploads.'
            ));
          }
          await Promise.race([this.prepareOpenAIInlineFallbacks(context, current, reply, path, prepared, config), stopped]);
        } else {
          // 优先复用/上传 Files API；对未知端点的图片及降级后的附件再补充 base64 / 内联文本兜底
          await Promise.race([this.prepareOpenAIReplyFiles(context, current, config, reply, path, prepared), stopped]);
          if (!reply.stopped) {
            if (getNativeOpenAIFileCapability(config.baseUrl) === 'unsupported') prepared.clear();
            const hydrated = this.session(session.id) ?? current;
            await Promise.race([this.prepareOpenAIInlineFallbacks(context, hydrated, reply, visibleMessages(hydrated),
              prepared, config), stopped]);
          }
        }
      }
    } finally {
      reply.stopPreparing = undefined;
    }
    return prepared;
  }

  private async prepareOpenAIReplyFiles(context: common.UIAbilityContext, session: NativeConversation,
    config: NativeChatConfig, reply: NativeReply, path: NativeConversationMessage[],
    prepared: Map<string, NativeChatFileRef>): Promise<void> {
    const cap = getNativeOpenAIFileCapability(config.baseUrl);
    const prompt = path[path.length - 2];
    for (const item of prompt?.files ?? []) {
      if (reply.stopped) return;
      if (cap === 'unknown' && item.isImage && !(item.serverId && item.serverBinding === reply.attachmentBinding)) {
        continue;
      }
      if (item.serverId && item.serverBinding === reply.attachmentBinding) {
        prepared.set(item.id, { serverId: item.serverId, isImage: item.isImage, name: item.name });
        continue;
      }
      const result = await this.prepareReplyFile(context, session, config, reply, item);
      if (result.file) {
        prepared.set(result.attachmentId ?? item.id, result.file);
      } else if (result.failure) {
        if (getNativeOpenAIFileCapability(config.baseUrl) === 'unsupported' &&
          (item.isImage || canInlineNativeTextFile(item.name, item.size))) {
          continue;
        }
        reply.message.failure = {
          kind: 'upload', detail: result.failure.detail, status: result.failure.status, uploadFiles: [result.failure],
        };
        throw new Error(result.failure.detail);
      }
    }
    const latestCap = getNativeOpenAIFileCapability(config.baseUrl);
    if (latestCap !== 'deepseek-flat' && latestCap !== 'openai-nested') {
      return;
    }
    const promptImages = (prompt?.files ?? []).filter((file: NativeAttachment): boolean => file.isImage).length;
    const historyFiles = this.collectActiveHistoryFiles(session, path);
    let imageBudget = Math.max(0, MAX_NATIVE_REQUEST_IMAGES - promptImages);
    for (let fileIndex = historyFiles.length - 1; fileIndex >= 0 && !reply.stopped; fileIndex--) {
      if (getNativeOpenAIFileCapability(config.baseUrl) === 'unsupported') {
        return;
      }
      const item = historyFiles[fileIndex];
      if (item.isImage) {
        if (imageBudget <= 0) continue;
        imageBudget -= 1;
      }
      if (item.serverId && item.serverBinding === reply.attachmentBinding) {
        prepared.set(item.id, { serverId: item.serverId, isImage: item.isImage, name: item.name });
        continue;
      }
      const result = await this.prepareReplyFile(context, session, config, reply, item);
      if (result.file) {
        prepared.set(result.attachmentId ?? item.id, result.file);
      } else if (result.failure && (result.failure.status === 401 || result.failure.status === 402)) {
        reply.message.failure = {
          kind: 'upload', detail: result.failure.detail, status: result.failure.status, uploadFiles: [result.failure],
        };
        throw new Error(result.failure.detail);
      }
    }
  }

  private collectActiveHistoryFiles(session: NativeConversation, path: NativeConversationMessage[]): NativeAttachment[] {
    const historySlice = path.length >= 2 ? path.slice(0, path.length - 2) : [];
    const projected = projectNativeContextItems(session, historySlice, path[path.length - 2]?.files);
    const out: NativeAttachment[] = [];
    const seen = new Set<string>();
    for (const file of path[path.length - 2]?.files ?? []) seen.add(file.id);
    for (const item of projected) {
      const files = item.kind === 'compaction' ? (item.carriedFiles ?? []) : (item.round?.question.files ?? []);
      for (const f of files) {
        if (!seen.has(f.id)) {
          seen.add(f.id);
          out.push(f);
        }
      }
    }
    return out;
  }

  private attachmentRequestError(reply: NativeReply, item: NativeAttachment, reason: string): Error {
    const detail = (item.name.slice(0, 120) + ' · ' + reason).slice(0, 512);
    reply.message.failure = { kind: 'upload', detail, uploadFiles: [{ id: item.id, detail, retryable: item.local }] };
    return new Error(detail);
  }

  private prepareRequestMessages(session: NativeConversation, config: NativeChatConfig, reply: NativeReply,
    prepared: Map<string, NativeChatFileRef>, rejectedImages: Set<string>, imageCap: number): NativeChatMessage[] {
    const current = this.session(session.id);
    const path = current ? visibleMessages(current) : [];
    const prompt = path[path.length - 2];
    if (!current || path[path.length - 1]?.id !== reply.message.id || prompt?.role !== 'user' ||
      this.settings.attachmentBinding !== reply.attachmentBinding) {
      throw new Error(this.label('会话或账号已切换，请重试', 'Chat or account changed. Please retry.'));
    }
    const messages = this.buildPreparedMessages(current, config, reply, prepared, rejectedImages, imageCap);
    const last = messages[messages.length - 1];
    const sent = last?.role === 'user' ? last.files ?? [] : [];
    const expected = prompt.files ?? [];
    for (let i = 0; i < expected.length; i++) {
      const item = expected[i];
      const ref = prepared.get(item.id);
      if (!ref || sent[i] !== ref || !canSendNativeFileRef(config, ref)) {
        throw this.attachmentRequestError(reply, item, this.label(
          '附件无法加入本轮请求，请检查原件、格式及数量后重试。', 'Attachment missing. Check the original, format and count.'));
      }
    }
    // Streaming usage events are cumulative snapshots of this one request.
    reply.usageBeforeRequest = reply.message.usage;
    reply.requestRevision = current.compactionsUpdatedAt ?? 0;
    reply.reportedInput = undefined;
    const batch = this.nextCompactionBatch.get(session.id);
    if (batch) {
      reply.compactionBatch = batch;
      this.nextCompactionBatch.delete(session.id);
    }
    if (reply.compactionBatch) {
      const stats = inspectNativeContextStats(current, path.slice(0, path.length - 2));
      void recordNativeFeedbackLog(this.host(), 'info', 'context', 'Next request',
        `batch=${reply.compactionBatch} ${nativeContextDiagnostics(stats)} ${nativeRequestDiagnostics(messages)}`);
    }
    return messages;
  }

  private restoreFailedAttachmentDraft(reply: NativeReply): void {
    const draft = reply.outboundDraft;
    if (!draft || this.deletingSessionIds.has(reply.sessionId) || !this.session(reply.sessionId)) return;
    const active = this.history.activeId === reply.sessionId;
    const newer = this.drafts.get(reply.sessionId);
    if (active ? !!this.draft || this.draftFiles.length > 0 : !!newer?.text || !!newer?.files.length) return;
    this.drafts.set(reply.sessionId, draft);
    if (active) this.restoreDraft(reply.sessionId);
    this.scheduleDraftSave(true);
  }

  private buildPreparedMessages(session: NativeConversation, config: NativeChatConfig,
    reply: NativeReply, prepared: Map<string, NativeChatFileRef>, rejectedImages: Set<string>,
    imageCap: number): NativeChatMessage[] {
    const messages: NativeChatMessage[] = [];
    const current = this.session(session.id) ?? session;
    const path = visibleMessages(current);
    const prompt = path[path.length - 2];
    const usesFiles = !!config.accountToken || config.protocol === 'anthropic';
    if (reply.stopped) return [];
    let previousReminder: string | undefined;

    const appendTurnMessage = (message: NativeConversationMessage,
      associatedReply: NativeConversationMessage | undefined,
      isCurrentPrompt: boolean): void => {
      const files: NativeChatFileRef[] = [];
      let rejectedImageRemoved = false;
      if (message.role === 'user') {
        for (const item of message.files ?? []) {
          const file = prepared.get(item.id);
          if (!file) continue;
          if (file.isImage && file.serverId && rejectedImages.has(file.serverId)) {
            rejectedImageRemoved = true;
          } else {
            files.push(file);
          }
        }
      }
      let content = message.content || (rejectedImageRemoved && files.length === 0 ? '[图片]' : '');
      if (message.role === 'user') {
        const recalledBlock = isCurrentPrompt
          ? (reply.transientRecallBlock || reply.message.recalledMemory?.blockText)
          : associatedReply?.recalledMemory?.blockText;
        if (recalledBlock) {
          content = content
            ? `${recalledBlock}\n\n${content}`
            : recalledBlock;
        }
        if (isCurrentPrompt) {
          const studioPrefix = this.studioActiveTurnPrefix.get(reply.message.id);
          if (studioPrefix) {
            content = content ? `${studioPrefix}\n\n${content}` : studioPrefix;
          }
        }
      }
      if (content || files.length) {
        const reminder = isCurrentPrompt ? reply.message.latestReminder : associatedReply?.latestReminder;
        if (message.role === 'user' && reminder && reminder !== previousReminder && usesFiles) {
          messages.push({ role: 'latest_reminder', content: reminder });
          previousReminder = reminder;
        }
        const readLinks = message.role === 'assistant' ? message.readLinks : undefined;
        messages.push({
          role: message.role,
          content: content,
          files: files,
          readLinks: usesFiles ? readLinks?.filter((link: NativeReadLink): boolean =>
            useNativeReadLink(link, reply.attachmentBinding, config.baseUrl, !!config.accountToken)) : readLinks,
          prefillBlocks: message.role === 'assistant' ? message.prefillBlocks : undefined,
        });
      }
    };

    const historySlice = path.length >= 2 ? path.slice(0, path.length - 2) : [];
    const projected = projectNativeContextItems(current, historySlice, prompt?.files);
    // Build attachment-specific descriptions only after all filters and the image cap.
    const descriptions = new Map<number, NativeCompactionSpan>();
    const carriedFiles = new Map<number, NativeAttachment[]>();
    for (const item of projected) {
      if (item.kind === 'compaction' && item.span) {
        const carried = item.carriedFiles ?? [];
        descriptions.set(messages.length, item.span);
        carriedFiles.set(messages.length, carried);
        const compFiles: NativeChatFileRef[] = [];
        for (const att of carried) {
          const ref = prepared.get(att.id);
          if (!ref || !canSendNativeFileRef(config, ref)) continue;
          if (ref.isImage && ref.serverId && rejectedImages.has(ref.serverId)) continue;
          compFiles.push(ref);
        }
        messages.push({ role: 'user', content: '', files: compFiles.length > 0 ? compFiles : undefined });
        messages.push({ role: 'assistant', content: '' });
      } else if (item.kind === 'round' && item.round) {
        appendTurnMessage(item.round.question, item.round.reply, false);
        if (messages.length > 0 && messages[messages.length - 1].role === 'user') {
          appendTurnMessage(item.round.reply, undefined, false);
        }
      }
    }

    if (prompt && prompt.role === 'user') {
      appendTurnMessage(prompt, reply.message, true);
    }
    const limited = limitNativeRequestImages(messages, imageCap);
    descriptions.forEach((span: NativeCompactionSpan, index: number): void => {
      const sent = limited[index].files ?? [];
      const included = (carriedFiles.get(index) ?? []).filter((file: NativeAttachment): boolean => {
        const ref = prepared.get(file.id);
        return ref !== undefined && sent.includes(ref);
      });
      const pair = toNativeCompactionMessagePair(span, included);
      limited[index].content = pair.userText;
      limited[index + 1].content = pair.assistantText;
    });
    return limited;
  }

  private async prepareReplyFiles(context: common.UIAbilityContext, session: NativeConversation, config: NativeChatConfig,
    reply: NativeReply, path: NativeConversationMessage[], prepared: Map<string, NativeChatFileRef>): Promise<void> {
    const attempts = new Map<string, Promise<NativePreparedReplyFile>>();
    const prepare = (item: NativeAttachment): Promise<NativePreparedReplyFile> => {
      const previous = attempts.get(item.id);
      if (previous) return previous;
      const attempt = this.prepareReplyFile(context, session, config, reply, item).then(
        (result: NativePreparedReplyFile): NativePreparedReplyFile => {
          if (result.file) prepared.set(result.attachmentId ?? item.id, result.file);
          return result;
        });
      attempts.set(item.id, attempt);
      return attempt;
    };
    const prompt = path[path.length - 2];
    const currentFiles = await Promise.all((prompt?.files ?? []).map(prepare));
    if (reply.stopped) return;
    const failures: NativeFailedUpload[] = [];
    for (const result of currentFiles) {
      if (result.failure && !failures.some((file: NativeFailedUpload): boolean => file.id === result.failure?.id)) {
        failures.push(result.failure);
      }
    }
    if (failures.length > 0) {
      reply.message.failure = {
        kind: 'upload', detail: failures[0].detail, status: failures[0].status, uploadFiles: failures,
      };
      throw new Error(failures[0].detail);
    }
    // Older rounds use available attachments up to the 600-image request budget, walking backwards from newest turns.
    const promptImages = (prompt?.files ?? []).filter((file: NativeAttachment): boolean => file.isImage).length;
    const historyFiles = this.collectActiveHistoryFiles(session, path);
    let imageBudget = Math.max(0, MAX_NATIVE_REQUEST_IMAGES - promptImages);
    for (let fileIndex = historyFiles.length - 1; fileIndex >= 0 && !reply.stopped; fileIndex--) {
      const item = historyFiles[fileIndex];
      if (item.isImage) {
        if (imageBudget <= 0) {
          continue;
        }
        imageBudget -= 1;
      }
      const histResult = await prepare(item);
      if (histResult.failure && (histResult.failure.status === 401 || histResult.failure.status === 402)) {
        reply.message.failure = {
          kind: 'upload', detail: histResult.failure.detail, status: histResult.failure.status, uploadFiles: [histResult.failure],
        };
        throw new Error(histResult.failure.detail);
      }
    }
  }

  private async prepareReplyFile(context: common.UIAbilityContext, session: NativeConversation, config: NativeChatConfig,
    reply: NativeReply, original: NativeAttachment): Promise<NativePreparedReplyFile> {
    let file = original;
    try {
      if (file.serverId && file.serverBinding === reply.attachmentBinding) {
        return { file: { serverId: file.serverId, isImage: file.isImage } };
      }
      if (!file.local) {
        const hydrated = await hydrateImportedAttachment(context, session, file);
        if (!hydrated) return {};
        if (reply.stopped || !this.updatePreparedAttachment(session.id, file.id, hydrated)) {
          await this.attachments.remove(context, hydrated).catch(() => {});
          return {};
        }
        file = hydrated;
      }
      if (reply.stopped || this.settings.attachmentBinding !== reply.attachmentBinding) return {};
      reply.uploadingIds.push(file.id);
      this.paintLiveReplies();
      try {
        const serverId = await this.attachments.upload(context, config, file);
        const ready: NativeAttachment = {
          id: file.id, name: file.name, size: file.size, isImage: file.isImage, mimeType: file.mimeType,
          purpose: file.purpose, createdAt: file.createdAt, serverId, serverBinding: reply.attachmentBinding,
          archiveId: file.archiveId, nativeAvifPreview: file.nativeAvifPreview, local: file.local,
        };
        const keepResult = !reply.stopped || this.stoppedUploadReplies.has(reply.client);
        if (keepResult && this.settings.attachmentBinding === reply.attachmentBinding) {
          const updated = this.updatePreparedAttachment(session.id, file.id, ready);
          if (updated && reply.stopped) void this.save(context);
        }
        return reply.stopped ? {} : { attachmentId: file.id, file: { serverId, isImage: file.isImage } };
      } finally {
        reply.uploadingIds = reply.uploadingIds.filter((id: string): boolean => id !== file.id);
        if (reply.stopped) {
          if (reply.uploadingIds.length === 0 && this.stoppedUploadReplies.delete(reply.client)) {
            this.trimConversationCache();
          }
        } else {
          this.paintLiveReplies();
        }
      }
    } catch (cause) {
      if (reply.stopped) return {};
      const detail = cause instanceof NativeAttachmentValidationError ? this.attachmentValidationMessage(cause) :
        (cause as Error)?.message || '';
      const error = cause instanceof NativeAttachmentUploadError ? cause : undefined;
      if (error?.filesEndpointUnsupported && !config.accountToken &&
        (config.protocol === 'openai' || !config.protocol)) {
        setNativeOpenAIFileCapability(config.baseUrl, 'unsupported');
      }
      if (error?.quota && !reply.uploadQuotaShown && this.visible && !this.signingOut &&
        this.history.activeId === session.id && this.session(session.id) && !this.deletingSessionIds.has(session.id) &&
        this.reply(session.id)?.client === reply.client && this.settings.attachmentBinding === reply.attachmentBinding) {
        reply.uploadQuotaShown = true;
        this.showUploadQuota(error.quota);
      }
      return { failure: { id: file.id, detail: detail.slice(0, 512), retryable: !(cause instanceof NativeAttachmentValidationError) && (error?.retryable ?? true),
        status: error?.status } };
    }
  }

  private updatePreparedAttachment(sessionId: string, originalId: string, file: NativeAttachment): boolean {
    const current = this.session(sessionId);
    if (!current || this.deletingSessionIds.has(sessionId)) return false;
    const next = replaceConversationAttachment(current, originalId, file);
    if (next === current) return false;
    this.history = upsertConversation(this.history, next);
    return true;
  }

  private usableContextReply(session: NativeConversation, message: NativeConversationMessage | undefined): boolean {
    return !!message && message.role === 'assistant' && !!message.content && message.stopReason !== 'refusal' &&
      (message.status === 'done' || message.status === 'stopped') && nativeArchivedReplyTemplate(session, message.id) === undefined;
  }

  private startReply(session: NativeConversation, parentId: string | null,
    prompt?: NativeConversationMessage, clearDraft: boolean = false): boolean {
    if (!this.loaded || session.unloaded || session.unreadable || !this.canModifyHistory() || this.reply(session.id)) {
      return false;
    }
    const config = this.requestConfig();
    if (!config.accountToken && (!config.baseUrl || !config.model ||
      (!config.apiKey && !allowsKeylessNativeApi(config.baseUrl, this.settings.protocol)))) {
      this.openSettings('account');
      return false;
    }
    const message = createConversationMessage('assistant', '', '', Date.now(), 'pending',
      config.accountToken ? 'deepseek-flash' : config.model);
    message.billingSource = resolveNativeBillingSource(this.settings, this.isUsingRankAIFree(), !!config.accountToken);
    message.thinking = config.thinking;
    message.search = config.search;
    message.canPrefill = true;
    config.requestTitle = !session.title;
    const next = appendBranch(session, parentId, prompt ? [prompt, message] : [message], Date.now(), false);
    const reply: NativeReply = {
      sessionId: next.id, message, client: new NativeChatClient(), stopped: false, uploadingIds: [],
      attachmentBinding: this.settings.attachmentBinding,
    };
    this.replies = [...this.replies, reply];
    this.syncReplyKeepAlive();
    if (clearDraft) {
      if (this.draftFiles.length) reply.outboundDraft = { text: this.draft, files: this.draftFiles.slice() };
      void this.persistDrafts();
      this.draftHistoryWrites.set(message.id, next.id);
      const draftId = this.history.activeId ?? '';
      this.drafts.delete(draftId);
      this.draft = '';
      this.draftFiles = [];
      this.draftDirty = true;
    }
    this.history = upsertConversation(this.history, next, true);
    this.status = '';
    this.compactToolsOpen = false;
    if (!this.wide()) {
      this.getUIContext().getFocusController().clearFocus();
    } else if (clearDraft) {
      setTimeout(() => {
        if (this.visible && this.history.activeId === next.id) {
          this.getUIContext().getFocusController().requestFocus('nuwa-composer');
        }
      }, 0);
    }
    this.jumpToNewestMessages();
    reply.completion = this.receive(this.host(), config, next, reply);
    return true;
  }

  private streamMessage(reply: NativeReply, status: string): NativeConversationMessage {
    return {
      id: reply.message.id, role: 'assistant', createdAt: reply.message.createdAt,
      parentId: reply.message.parentId, content: reply.message.content, reasoning: reply.message.reasoning,
      model: reply.message.model, status,
      failure: reply.message.failure,
      stopReason: reply.message.stopReason, canPrefill: reply.message.canPrefill, creationStage: reply.message.creationStage,
      thinking: reply.message.thinking, search: reply.message.search, thinkingSignature: reply.message.thinkingSignature,
      prefillBlocks: reply.message.prefillBlocks,
      latestReminder: reply.message.latestReminder,
      sources: reply.message.sources, citations: reply.message.citations, toolTimeline: reply.message.toolTimeline,
      readLinks: reply.message.readLinks,
      usage: reply.message.usage,
      recalledMemory: reply.message.recalledMemory,
    };
  }

  private historyWithPartialReplies(): NativeConversationState {
    let state = this.history;
    for (const reply of this.replies) {
      const session = state.sessions.find((item: NativeConversation): boolean => item.id === reply.sessionId);
      const pending = session?.messages.find((message: NativeConversationMessage): boolean => message.id === reply.message.id);
      if (session && pending?.status === 'pending' &&
        (reply.message.content || reply.message.reasoning || reply.message.latestReminder || reply.message.stopReason ||
          reply.message.toolTimeline?.steps.length || reply.message.sources?.length || reply.message.readLinks?.length)) {
        state = upsertConversation(state, updateConversationMessage(session, this.streamMessage(reply, 'streaming')));
      }
    }
    return state;
  }

  private invalidateReplyFiles(session: NativeConversation, sent: NativeChatMessage[], error: NativeModelError,
    binding: string, prepared: Map<string, NativeChatFileRef>): boolean {
    const sentFiles = new Set<NativeChatFileRef>();
    for (const message of sent) {
      for (const file of message.files ?? []) {
        if (file.serverId && (!error.fileIds.length || error.fileIds.includes(file.serverId))) sentFiles.add(file);
      }
    }
    const current = this.session(session.id);
    if (!current) return false;
    let invalidated = false;
    for (const message of visibleMessages(current)) {
      for (const file of message.files ?? []) {
        const ref = prepared.get(file.id);
        if (!ref || !sentFiles.has(ref) || !file.local || file.serverId !== ref.serverId ||
          file.serverBinding !== binding) continue;
        const updated: NativeAttachment = {
          id: file.id, name: file.name, size: file.size, isImage: file.isImage, mimeType: file.mimeType,
          purpose: file.purpose, createdAt: file.createdAt, serverId: null,
          archiveId: file.archiveId, nativeAvifPreview: file.nativeAvifPreview, local: file.local,
        };
        if (this.updatePreparedAttachment(session.id, file.id, updated)) invalidated = true;
      }
    }
    return invalidated;
  }

  private waitForFileRetry(reply: NativeReply, attempt: number): Promise<void> {
    return new Promise<void>((resolve): void => {
      const finish = (): void => {
        clearTimeout(timer);
        reply.resumeRetry = undefined;
        resolve();
      };
      const timer = setTimeout(finish, 1000 * 2 ** attempt);
      reply.resumeRetry = finish;
    });
  }

  private async requestReply(context: common.UIAbilityContext, config: NativeChatConfig,
    session: NativeConversation, reply: NativeReply): Promise<NativeReplyOutcome | undefined> {
    await this.loadRejectedHistoryImages(context, reply.attachmentBinding);
    const rejectedImages = this.historyImageRejections(reply.attachmentBinding);
    const prefixBlocks = config.prefill?.blocks ?? [];
    const previousSources = reply.message.sources ?? [];
    const previousCitations = reply.message.citations ?? [];
    const previousTextLength = reply.message.content.length;
    const maxSkippedBadImages = 60;
    let skippedBadImages = 0;
    let fileRetries = 0;
    let imageCap = MAX_NATIVE_REQUEST_IMAGES;
    let cachedPrepared: Map<string, NativeChatFileRef> | null = null;
    const geminiMode = !config.accountToken && config.protocol === 'gemini';
    const openAIMode = !config.accountToken && (config.protocol === 'openai' || !config.protocol);
    let geminiIncludeThinking = geminiMode && config.thinking === true;
    let geminiEnableSearch = geminiMode && config.search === true;
    let forceInlineOpenAI = false;
    const initialOpenAICap = openAIMode ? getNativeOpenAIFileCapability(config.baseUrl) : 'unknown';
    let openAIFileBlockStyle: NativeOpenAIFileBlockStyle =
      initialOpenAICap === 'openai-nested' ? 'openai-nested' : 'deepseek-flat';
    let triedOpenAIFileBlockFallback = false;
    let openAISearchMode: NativeOpenAISearchMode = openAIMode && config.search === true
      ? getNativeOpenAISearchMode(config.baseUrl, config.model)
      : 'none';
    const triedOpenAISearchModes: Set<NativeOpenAISearchMode> = new Set<NativeOpenAISearchMode>();
    if (openAISearchMode !== 'none') {
      triedOpenAISearchModes.add(openAISearchMode);
    }
    let openAIIncludeThinking = openAIMode && shouldIncludeNativeOpenAIThinking(config.baseUrl, config.model);
    if (!config.omitExtended && config.search !== true) {
      const latestForStats = this.session(session.id) ?? session;
      const fullPath = visibleMessages(latestForStats);
      const promptMsg = fullPath.length >= 2 ? fullPath[fullPath.length - 2] : undefined;
      const histSlice = fullPath.length >= 2 ? fullPath.slice(0, fullPath.length - 2) : [];
      const promptContent = promptMsg?.role === 'user' ? promptMsg.content : '';
      const hasUrl = /https?:\/\//i.test(promptContent);
      const stats = inspectNativeContextStats(latestForStats, histSlice);
      const promptTok = estimateNativeTextTokens(promptContent);
      if (this.sessionsRequiring1M.has(session.id)) {
        const projectedFor1M = projectNativeContextItems(latestForStats, histSlice);
        if (!hasUrl && shouldReleaseNative1MMode(stats.effectiveTokens, promptTok, projectedFor1M)) {
          this.sessionsRequiring1M.delete(session.id);
        } else {
          config.omitExtended = true;
        }
      }
      if (!config.omitExtended && !hasUrl && stats.effectiveTokens + promptTok >= PROACTIVE_1M_TOKEN_THRESHOLD) {
        config.omitExtended = true;
        this.sessionsRequiring1M.add(session.id);
      }
    }
    while (!reply.stopped) {
      let messages: NativeChatMessage[];
      try {
        if (!cachedPrepared) {
          cachedPrepared = await this.prepareReplyAttachmentMap(context, session, config, reply, forceInlineOpenAI);
        }
        if (reply.stopped) return undefined;
        messages = this.prepareRequestMessages(session, config, reply, cachedPrepared, rejectedImages, imageCap);
      } catch (cause) {
        const detail = cause instanceof Error ? cause.message : '';
        if (!reply.stopped && !reply.message.failure) {
          reply.message.failure = { kind: 'upload', detail: detail.slice(0, 512) };
        }
        throw new Error(detail);
      }
      if (reply.stopped) return undefined;
      let usedOpenAIFileBlock = false;
      if (openAIMode && !forceInlineOpenAI) {
        for (const msg of messages) {
          for (const file of msg.files ?? []) {
            if (file.serverId && !file.dataUrl && !file.inlineText) {
              usedOpenAIFileBlock = true;
              break;
            }
          }
          if (usedOpenAIFileBlock) break;
        }
        config.openAIFileBlockStyle = openAIFileBlockStyle;
        config.openAISearchMode = openAISearchMode;
        config.openAIIncludeThinking = openAIIncludeThinking;
      } else if (openAIMode) {
        config.openAIFileBlockStyle = openAIFileBlockStyle;
        config.openAISearchMode = openAISearchMode;
        config.openAIIncludeThinking = openAIIncludeThinking;
      } else if (geminiMode) {
        config.geminiIncludeThinking = geminiIncludeThinking;
        config.geminiEnableSearch = geminiEnableSearch;
      }
      let confirmedOpenAICapabilities = false;
      config.requestTitle = config.requestTitle === true && !this.session(session.id)?.title;
      const sources = new NativeChatSources(previousSources, previousCitations, previousTextLength);
      const timeline = new NativeToolTimeline();
      const readLinks = new NativeReadLinkCollector(isOfficialNativeReadLinkRoute(config.baseUrl, !!config.accountToken) ?
        undefined : reply.attachmentBinding);
      const prefix = reply.message.content;
      const reasoningBeforeRequest = reply.message.reasoning;
      const prefixTimeline = reply.message.toolTimeline;
      let hasTimeline = false;
      try {
        const outcome = await reply.client.send(config, messages, (content: string, reasoning: string,
          outcome?: NativeReplyOutcome): void => {
          if (reply.stopped || reply.message.stopReason === 'refusal') return;
          if (openAIMode && !confirmedOpenAICapabilities && (content.length > 0 || reasoning.length > 0)) {
            confirmedOpenAICapabilities = true;
            if (usedOpenAIFileBlock) {
              setNativeOpenAIFileCapability(config.baseUrl, openAIFileBlockStyle);
            }
            if (openAISearchMode !== 'none') {
              setNativeOpenAISearchMode(config.baseUrl, config.model, openAISearchMode);
            }
          }
          if (outcome?.stopReason === 'refusal') {
            this.applyReplyOutcome(reply, outcome, prefixBlocks);
            this.paintLiveReplies();
            void this.save(context, true);
            return;
          }
          reply.message.content += content;
          reply.message.reasoning += reasoning;
          if (outcome) this.applyReplyOutcome(reply, outcome, prefixBlocks);
          this.paintLiveReplies();
          this.scheduleStreamCheckpoint(context);
        }, (event: string, outcome: NativeReplyOutcome): void => {
          if (reply.stopped || reply.message.stopReason === 'refusal') return;
          this.applyReplyOutcome(reply, outcome, prefixBlocks);
          if (outcome.stopReason === 'refusal') {
            this.paintLiveReplies();
            void this.save(context, true);
            return;
          }
          const readLink = readLinks.apply(event, reply.message.content.length);
          if (readLink) {
            reply.message.readLinks = [...(reply.message.readLinks ?? []), readLink]
              .sort((left: NativeReadLink, right: NativeReadLink): number => left.offset - right.offset);
          }
          const changed = timeline.apply(event);
          if (changed) {
            hasTimeline = true;
            reply.message.toolTimeline = this.mergeReplyTimeline(prefix, prefixTimeline, timeline.snapshot());
          }
          const changedSources = sources.apply(event);
          if (changedSources) {
            reply.message.sources = sources.snapshot();
            reply.message.citations = sources.citationSnapshot();
          }
          if (changed || changedSources || readLink) {
            this.paintLiveReplies();
            this.scheduleStreamCheckpoint(context);
          }
        }, (title: string): void => { this.applyReplyTitle(context, config, reply, title); });
        if (!reply.stopped) this.applyReplyOutcome(reply, outcome, prefixBlocks);
        return outcome;
      } catch (cause) {
        if (!(cause instanceof NativeModelError)) {
          throw new Error(cause instanceof Error ? cause.message : '');
        }
        if (cause.receivedContent || reply.stopped || reply.message.content !== prefix ||
          reply.message.reasoning !== reasoningBeforeRequest) {
          throw cause;
        }
        if (geminiMode && geminiIncludeThinking && cause.thinkingParamRejected) {
          geminiIncludeThinking = false;
          continue;
        }
        if (geminiMode && geminiEnableSearch && (cause.searchParamRejected || cause.geminiSearchQuotaRejected)) {
          geminiEnableSearch = false;
          continue;
        }
        if (openAIMode && openAISearchMode !== 'none' && cause.searchParamRejected) {
          const nextMode = nextNativeOpenAISearchFallback(openAISearchMode, triedOpenAISearchModes, config.baseUrl);
          openAISearchMode = nextMode;
          triedOpenAISearchModes.add(nextMode);
          if (nextMode === 'none') {
            setNativeOpenAISearchMode(config.baseUrl, config.model, 'none');
          }
          continue;
        }
        if (openAIMode && openAIIncludeThinking && cause.thinkingParamRejected) {
          markNativeOpenAIThinkingUnsupported(config.baseUrl, config.model);
          openAIIncludeThinking = false;
          continue;
        }
        if (openAIMode && usedOpenAIFileBlock && cause.modelFileUnsupported) {
          reply.message.failure = { kind: 'upload', detail: this.label('当前模型不支持本轮附件，请切换模型或移除附件。',
            'The current model does not support these attachments. Choose another model or remove them.') };
          throw cause;
        }
        if (openAIMode && usedOpenAIFileBlock && cause.fileBlockRejected) {
          if (!triedOpenAIFileBlockFallback && !isDeepSeekOfficialNativeHost(config.baseUrl)) {
            triedOpenAIFileBlockFallback = true;
            openAIFileBlockStyle = openAIFileBlockStyle === 'deepseek-flat' ? 'openai-nested' : 'deepseek-flat';
            continue;
          }
          if (!forceInlineOpenAI) {
            setNativeOpenAIFileCapability(config.baseUrl, 'unsupported');
            forceInlineOpenAI = true;
            cachedPrepared = null;
            continue;
          }
        }
        if (cause.inputLimit && usesExtendedNativeRequest(config, messages)) {
          config.omitExtended = true;
          this.sessionsRequiring1M.add(session.id);
          if (config.search === true) {
            this.toast(this.label(
              '当前对话超过 32K，已切至长上下文模式（本轮暂不联网搜索，整理记忆后可恢复）',
              'Context exceeds 32K; switched to 1M mode without web search'
            ));
          }
          continue;
        }
        if (cause.maxImagesLimit > 0 && cause.maxImagesLimit < imageCap) {
          imageCap = cause.maxImagesLimit;
          continue;
        }
        if (cause.imageMessageIndex >= 0) {
          const resolved = this.resolveBadHistoryImageIds(
            messages, cause.imageMessageIndex, cause.imageBlockIndex, rejectedImages
          );
          if (resolved.ids.length > 0 && skippedBadImages < maxSkippedBadImages) {
            let added = 0;
            for (const fileId of resolved.ids) {
              if (this.markRejectedHistoryImage(context, reply.attachmentBinding, fileId)) {
                added += 1;
              }
            }
            if (added > 0) {
              skippedBadImages += added;
              continue;
            }
          }
          if (resolved.isCurrentTurn) {
            reply.message.failure = { kind: 'unsupported-image', detail: '' };
            throw cause;
          }
        }
        if (cause.invalidFile && fileRetries < 2 &&
          this.invalidateReplyFiles(session, messages, cause, reply.attachmentBinding, cachedPrepared)) {
          cachedPrepared = null;
          void this.save(context);
          await this.waitForFileRetry(reply, fileRetries++);
          continue;
        }
        if (cause.invalidFile || cause.modelFileUnsupported) {
          reply.message.failure = { kind: 'upload', detail: this.label('附件已失效或不受支持，请重新添加后重试。',
            'Attachment expired or unsupported. Reattach it and retry.') };
        }
        throw cause;
      } finally {
        if (hasTimeline && reply.message.stopReason !== 'refusal') {
          reply.message.toolTimeline = this.mergeReplyTimeline(prefix, prefixTimeline, timeline.snapshot(false));
        }
      }
    }
    return undefined;
  }

  private applyReplyOutcome(reply: NativeReply, outcome: NativeReplyOutcome, prefixBlocks: NativePrefillBlock[]): void {
    const message = reply.message;
    if (message.stopReason === 'refusal') return;
    if (outcome.usage) {
      if (outcome.usage.inputTokens > 0) reply.reportedInput = outcome.usage.inputTokens;
      message.usage = mergeNativeRequestUsage(reply.usageBeforeRequest, outcome.usage, reply.requestRevision ?? 0);
    }
    if (outcome.stopReason) message.stopReason = outcome.stopReason;
    if (message.stopReason === 'refusal') {
      message.canPrefill = false;
      message.content = '';
      message.reasoning = '';
      message.thinkingSignature = undefined;
      message.prefillBlocks = undefined;
      message.citations = undefined;
      message.toolTimeline = undefined;
      message.readLinks = undefined;
      return;
    }
    message.canPrefill = outcome.canPrefill;
    if (outcome.thinkingSignature) message.thinkingSignature = outcome.thinkingSignature;
    if (outcome.prefillBlocks !== undefined) message.prefillBlocks = [...prefixBlocks, ...outcome.prefillBlocks];
  }

  private applyReplyTitle(context: common.UIAbilityContext, config: NativeChatConfig, reply: NativeReply,
    title: string): void {
    if (!config.requestTitle || reply.stopped || this.deletingSessionIds.has(reply.sessionId) || !title.trim()) return;
    const session = this.session(reply.sessionId);
    if (!session || session.title) return;
    config.requestTitle = false;
    this.history = renameConversation(this.history, session.id, title);
    void this.save(context, true);
  }

  private historyImageRejections(binding: string): Set<string> {
    if (this.rejectedImageBinding !== binding) {
      this.rejectedImageBinding = binding;
      this.rejectedHistoryImageOrder = [];
      this.rejectedHistoryImages = new Set<string>();
    }
    return this.rejectedHistoryImages;
  }

  private async loadRejectedHistoryImages(context: common.UIAbilityContext, binding: string): Promise<void> {
    if (!binding || this.rejectedImagesLoadedBinding === binding) {
      return;
    }
    this.historyImageRejections(binding);
    this.rejectedImagesLoadedBinding = binding;
    try {
      const store = await preferences.getPreferences(context, 'nuwa_rejected_history_images');
      const raw = await store.get('ids_' + binding, '') as string;
      if (!raw) return;
      const parsed: Object = JSON.parse(raw) as Object;
      if (!Array.isArray(parsed)) return;
      for (let i = 0; i < parsed.length; i++) {
        const id = parsed[i] as Object;
        if (typeof id === 'string' && id && !this.rejectedHistoryImages.has(id)) {
          this.rejectedHistoryImages.add(id);
          this.rejectedHistoryImageOrder.push(id);
        }
      }
      if (this.rejectedHistoryImageOrder.length > 500) {
        this.rejectedHistoryImageOrder = this.rejectedHistoryImageOrder.slice(-500);
        this.rejectedHistoryImages = new Set<string>(this.rejectedHistoryImageOrder);
      }
    } catch {
      // Ignore storage errors for cached bad-image skips.
    }
  }

  private markRejectedHistoryImage(context: common.UIAbilityContext, binding: string, fileId: string): boolean {
    const set = this.historyImageRejections(binding);
    if (!fileId || set.has(fileId)) {
      return false;
    }
    set.add(fileId);
    this.rejectedHistoryImageOrder.push(fileId);
    if (this.rejectedHistoryImageOrder.length > 500) {
      this.rejectedHistoryImageOrder = this.rejectedHistoryImageOrder.slice(-500);
      this.rejectedHistoryImages = new Set<string>(this.rejectedHistoryImageOrder);
    }
    const snapshot = this.rejectedHistoryImageOrder.slice();
    void preferences.getPreferences(context, 'nuwa_rejected_history_images').then(async (store: preferences.Preferences) => {
      await store.put('ids_' + binding, JSON.stringify(snapshot));
      await store.flush();
    }).catch(() => {});
    return true;
  }

  private resolveBadHistoryImageIds(
    messages: NativeChatMessage[],
    messageIndex: number,
    blockIndex: number,
    rejectedImages: Set<string>
  ): NativeBadImageResolution {
    let lastUserIndex = -1;
    for (let i = messages.length - 1; i >= 0; i--) {
      if (messages[i].role === 'user') {
        lastUserIndex = i;
        break;
      }
    }
    const nonReminderIndices: number[] = [];
    for (let i = 0; i < messages.length; i++) {
      if (messages[i].role !== 'latest_reminder') {
        nonReminderIndices.push(i);
      }
    }
    const candidates: number[] = [];
    if (messageIndex >= 0 && messageIndex < nonReminderIndices.length) {
      const mapped = nonReminderIndices[messageIndex];
      if (mapped !== messageIndex) {
        candidates.push(mapped);
      }
    }
    if (messageIndex >= 0 && messageIndex < messages.length) {
      candidates.push(messageIndex);
    }

    for (let c = 0; c < candidates.length; c++) {
      const cIdx = candidates[c];
      const msg = messages[cIdx];
      const files = msg.files ?? [];
      if (msg.role !== 'user' || files.length === 0) continue;
      if (cIdx === lastUserIndex) {
        return { ids: [], isCurrentTurn: true };
      }
      const indicesToCheck = [blockIndex, blockIndex - 1];
      for (let k = 0; k < indicesToCheck.length; k++) {
        const idx = indicesToCheck[k];
        if (idx >= 0 && idx < files.length) {
          const item = files[idx];
          if (item.isImage && item.serverId && !rejectedImages.has(item.serverId)) {
            return { ids: [item.serverId], isCurrentTurn: false };
          }
        }
      }
      const imageFiles = files.filter((file: NativeChatFileRef): boolean => file.isImage);
      if (blockIndex >= 0 && blockIndex < imageFiles.length) {
        const item = imageFiles[blockIndex];
        if (item.serverId && !rejectedImages.has(item.serverId)) {
          return { ids: [item.serverId], isCurrentTurn: false };
        }
      }
    }

    for (let c = 0; c < candidates.length; c++) {
      const cIdx = candidates[c];
      if (cIdx === lastUserIndex) continue;
      const msg = messages[cIdx];
      const files = msg.files ?? [];
      if (msg.role !== 'user' || files.length === 0) continue;
      const ids: string[] = [];
      for (let f = 0; f < files.length; f++) {
        const item = files[f];
        if (item.isImage && item.serverId && !rejectedImages.has(item.serverId)) {
          ids.push(item.serverId);
        }
      }
      if (ids.length > 0) {
        return { ids, isCurrentTurn: false };
      }
    }

    return { ids: [], isCurrentTurn: false };
  }

  private mergeReplyTimeline(prefix: string, previous: NativeToolTimelineView | undefined,
    current: NativeToolTimelineView): NativeToolTimelineView | undefined {
    if (!current.steps.length) return previous;
    const steps = previous?.steps.slice() ?? [];
    if (prefix) {
      const offset = previous?.answerOffset ?? 0;
      const text = prefix.slice(offset);
      if (text.trim()) {
        steps.push({ type: 'text', key: `prefill-${offset}-${prefix.length}`, text, startOffset: offset });
      }
    }
    for (const step of current.steps) {
      const adjusted: NativeToolTimelineStep = {
        type: step.type, key: `${prefix.length}-${step.key}`, kind: step.kind, status: step.status,
        queries: step.queries, resultUrls: step.resultUrls, hasSuccessfulSearch: step.hasSuccessfulSearch,
        pages: step.pages, patterns: step.patterns, text: step.text,
        startOffset: step.startOffset === undefined ? undefined : prefix.length + step.startOffset,
        active: step.active,
      };
      steps.push(adjusted);
    }
    return {
      steps, answer: '', answerOffset: prefix.length + current.answerOffset,
      thinkingSeconds: (previous?.thinkingSeconds ?? 0) + (current.thinkingSeconds ?? 0),
    };
  }

  private async receive(context: common.UIAbilityContext, config: NativeChatConfig,
    session: NativeConversation, reply: NativeReply): Promise<void> {
    void this.save(context);
    let error = false;
    const binding = this.bindingForSession(session.id);
    const boundCharacter = binding?.mode === 'character_chat' ? this.characterById(binding.characterId) : undefined;
    const boundGroup = binding?.mode === 'creation_session' ? this.projectById(binding.groupId) : undefined;
    try {
      if (!config.prefill) {
        let beforeSend = this.session(session.id) ?? session;
        if (boundCharacter && beforeSend.autoCompact !== true) {
          beforeSend = setConversationAutoCompact(beforeSend, true);
          this.history = upsertConversation(this.history, beforeSend);
        }
        const shouldAutoCompact = boundCharacter !== undefined ||
          (this.settings.autoCompactEnabled && beforeSend.autoCompact === true);
        if (shouldAutoCompact && !this.compactionRunners.has(session.id)) {
          await this.runAutoCompactionBeforeSend(context, session.id, reply);
        }
      }
      if (reply.stopped) return;
      if (!config.prefill || boundCharacter) {
        const latest = this.session(session.id) ?? session;
        const currentPath = visibleMessages(latest);
        const promptMsg = currentPath.length >= 2 ? currentPath[currentPath.length - 2] : undefined;
        const historySlice = currentPath.length >= 2 ? currentPath.slice(0, currentPath.length - 2) : [];
        if (!config.prefill && promptMsg && promptMsg.role === 'user') {
          const recalled = recallNativeRelevantHistory(promptMsg.content, latest, historySlice);
          if (recalled) {
            reply.transientRecallBlock = recalled.blockText;
            reply.message.recalledMemory = {
              roundNumbers: recalled.roundNumbers,
              spanTitles: recalled.spanTitles,
              blockText: recalled.blockText,
            };
            this.paintLiveReplies();
          }
        }
        if (boundCharacter && promptMsg && promptMsg.role === 'user') {
          const recentLines: string[] = [];
          for (const previous of this.completedStudioHistory(latest, historySlice, 3)) {
            recentLines.push(previous.content.trim().slice(0, 320));
          }
          const retrieval = retrieveLocalKnowledge(
            promptMsg.content,
            recentLines.join('\n'),
            [],
            boundCharacter,
            2400,
          );
          config.system = buildCharacterSystemPrompt(
            boundCharacter,
            undefined,
            retrieval.pinnedLore,
            retrieval.pinnedMemories,
            false,
            retrieval.activeStateMemories,
            promptMsg.content,
            config.search === true,
          );
          const dynPrefix = buildDynamicCharacterKnowledgePrefix(retrieval);
          if (dynPrefix.length > 0) {
            this.studioActiveTurnPrefix.set(reply.message.id, dynPrefix);
          }
        }
      }
      if (!config.prefill && (config.accountToken || config.protocol === 'anthropic')) {
        reply.message.latestReminder = createNativeLatestReminder(this.settings.locale, this.settings.location);
        void this.save(context);
      }
      if (boundGroup) {
        await this.runCreationDirectorTurn(context, config, this.session(session.id) ?? session, reply, boundGroup);
      } else {
        await this.requestReply(context, config, this.session(session.id) ?? session, reply);
      }
      if (!reply.stopped && reply.message.stopReason !== 'refusal') {
        const reason = reply.message.stopReason;
        if (reason === 'unknown' || reason === 'tool_use' || !reason) {
          throw new Error(this.label('模型未正常结束回复，请重试', 'Model reply did not finish normally. Please retry.'));
        }
        if (reason !== 'max_tokens' && !reply.message.content.trim()) {
          throw new Error(this.label('未收到有效回复正文，请重试', 'No reply text received. Please retry.'));
        }
      }
    } catch (cause) {
      error = !reply.stopped;
      if (error && !reply.message.failure) {
        const status = cause instanceof NativeModelError ? cause.status : undefined;
        const missingFile = cause instanceof NativeModelError && !cause.receivedContent &&
          (cause.invalidFile || cause.modelFileUnsupported || cause.fileBlockRejected || cause.maxImagesLimit > 0);
        reply.message.failure = {
          kind: missingFile ? 'upload' : cause instanceof NativeModelError && cause.kind === 'network' ? 'network' : 'response',
          detail: ((cause as Error).message || '').slice(0, 512),
          status: status && status >= 100 && status <= 599 ? status : undefined,
        };
      }
    } finally {
      this.studioActiveTurnPrefix.delete(reply.message.id);
      if (reply.compactionBatch) {
        const status = error ? 'failed' : reply.stopped ? 'stopped' : 'done';
        void recordNativeFeedbackLog(context, 'info', 'context', 'Next request settled',
          `batch=${reply.compactionBatch} status=${status} U=${reply.reportedInput ?? 'unknown'} expanded=unknown`);
      }
      const failure = reply.message.failure;
      if (error && (failure?.kind === 'upload' || failure?.kind === 'unsupported-image' ||
        (failure?.status === 413 && !reply.message.content))) {
        this.restoreFailedAttachmentDraft(reply);
      }
      if (error && failure) {
        void recordNativeFeedbackLog(context, 'error', 'chat', 'Model request failed',
          failure.status === undefined ? failure.kind : `${failure.kind} (HTTP ${failure.status})`);
      }
      let settledMessage: NativeConversationMessage | undefined = undefined;
      const current = this.session(session.id);
      if (current) {
        const message = this.streamMessage(reply, error ? 'error' : reply.stopped ? 'stopped' : 'done');
        settledMessage = message;
        this.history = upsertConversation(this.history, updateConversationMessage(current, message));
        if (!this.deletingSessions) {
          void this.save(context);
        }
      }
      this.replies = this.replies.filter((item: NativeReply): boolean => item.sessionId !== reply.sessionId);
      if (!this.replies.length) this.cancelStreamCheckpoint();
      this.syncReplyKeepAlive();
      this.queueBalanceRefresh(reply.attachmentBinding);
      if (!error && !reply.stopped && boundCharacter && settledMessage?.stopReason === 'end_turn' &&
        settledMessage.content.trim().length > 0) {
        void this.extractCharacterMemoriesFromSession(boundCharacter, session.id);
      }
      if (!error && !reply.stopped && settledMessage && !this.settings.ttsMuted &&
        this.visible && this.history.activeId === session.id) {
        this.readMessage(settledMessage);
      }
    }
  }

  private setReplyScreenKeepOn(active: boolean): void {
    if (this.replyKeepScreenOn === active) {
      return;
    }
    this.replyKeepScreenOn = active;
    try {
      void window.getLastWindow(this.host()).then((mainWindow: window.Window): Promise<void> =>
        mainWindow.setWindowKeepScreenOn(active)
      ).catch((): void => {});
    } catch {
      // Ignore window keep-screen-on errors on restricted hosts.
    }
  }

  private acquirePersistSuspendDelay(): void {
    if (this.replySuspendDelayId >= 0) {
      return;
    }
    try {
      const info: backgroundTaskManager.DelaySuspendInfo = backgroundTaskManager.requestSuspendDelay(
        'Nuwa persistence flush',
        (): void => {
          this.releaseReplySuspendDelay();
        }
      );
      this.replySuspendDelayId = info.requestId;
    } catch {
      // Ignore when the host denies or does not support transient tasks.
    }
  }

  private acquireReplySuspendDelay(): void {
    if (this.replySuspendDelayId >= 0 || !this.replies.length) {
      return;
    }
    try {
      const info: backgroundTaskManager.DelaySuspendInfo = backgroundTaskManager.requestSuspendDelay(
        'Nuwa streaming reply',
        (): void => {
          this.releaseReplySuspendDelay();
        }
      );
      this.replySuspendDelayId = info.requestId;
    } catch {
      // Ignore when the host denies or does not support transient tasks.
    }
  }

  private releaseReplySuspendDelay(): void {
    const id = this.replySuspendDelayId;
    if (id < 0) {
      return;
    }
    this.replySuspendDelayId = -1;
    try {
      backgroundTaskManager.cancelSuspendDelay(id);
    } catch {
      // System may already have expired the transient task.
    }
  }

  private syncReplyKeepAlive(): void {
    const active = this.replies.length > 0;
    this.setReplyScreenKeepOn(active);
    if (!active) {
      this.releaseReplySuspendDelay();
    } else if (!this.visible) {
      this.acquireReplySuspendDelay();
    }
  }

  private sendDraft(): void {
    const text = this.draft.trim();
    if (!this.canSendDraft()) {
      return;
    }
    let session = this.session();
    if (!session) {
      session = createConversation();
      if (this.settings.autoCompactEnabled) {
        session.autoCompact = true;
      }
    }
    const config = this.requestConfig();
    for (const entry of this.draftFiles) {
      const file = entry.item;
      try {
        validateNativeAttachmentBytes(file.name, file.isImage, file.size, config);
      } catch (error) {
        this.toast(file.name + ' · ' + this.attachmentValidationMessage(error as NativeAttachmentValidationError));
        return;
      }
    }
    const thread = visibleMessages(session);
    const message = createConversationMessage('user', text, '');
    message.files = this.draftFiles.map<NativeAttachment>((file: NativeDraftAttachment): NativeAttachment => file.item);
    if (this.startReply(session, thread.length ? thread[thread.length - 1].id : null, message, true)) {
      this.stopReadAloud();
    }
  }

  private compactionRequestConfig(): NativeChatConfig {
    // Always route context compaction to built-in free RankAI (thinking disabled) without consuming user API quota.
    return {
      baseUrl: RANKAI_BASE_URL,
      model: RANKAI_MODEL,
      apiKey: this.activeRankAISecret(),
      protocol: 'openai',
      thinking: false,
      openAIIncludeThinking: true,
      search: false,
      accountToken: '',
    };
  }

  private activeContextStats(): NativeContextStats {
    const current = this.session();
    if (!current || current.unloaded || current.unreadable) {
      return emptyNativeContextStats();
    }
    const path = this.messages();
    if (this.cachedContextStats &&
      current === this.cachedContextSession &&
      path === this.cachedContextPath &&
      current.compactions === this.cachedContextCompactions &&
      current.autoCompact === this.cachedContextAutoCompact) {
      return this.cachedContextStats;
    }
    const computed = inspectNativeContextStats(current, path);
    this.cachedContextSession = current;
    this.cachedContextPath = path;
    this.cachedContextCompactions = current.compactions;
    this.cachedContextAutoCompact = current.autoCompact;
    this.cachedContextStats = computed;
    return computed;
  }

  private currentSessionAutoCompact(): boolean {
    const current = this.session();
    if (current) {
      return current.autoCompact === true;
    }
    return this.settings.autoCompactEnabled;
  }

  private openContextSheet(): void {
    this.dismissComposerTooltip();
    this.getUIContext().getFocusController().clearFocus();
    this.contextSheetVisible = true;
  }

  private ensureActiveSessionForContextSettings(): NativeConversation {
    const existing = this.session();
    if (existing) return existing;
    const created = createConversation();
    if (this.settings.autoCompactEnabled) {
      created.autoCompact = true;
    }
    const emptyDraft = this.draft;
    const emptyFiles = this.draftFiles;
    this.drafts.delete('');
    this.history = upsertConversation(this.history, created, true);
    this.draft = emptyDraft;
    this.draftFiles = emptyFiles;
    this.rememberCurrentDraft();
    void this.save();
    return created;
  }

  private toggleActiveSessionAutoCompact(enabled: boolean): void {
    if (!enabled) {
      const current = this.session();
      if (current) {
        this.history = upsertConversation(this.history, setConversationAutoCompact(current, false));
        void this.save();
      } else {
        this.settings.autoCompactEnabled = false;
        void this.saveSettings();
      }
      return;
    }
    void this.getUIContext().getPromptAction().showDialog({
      title: this.label('开启自动上下文压缩？', 'Enable Auto Context Compaction?'),
      message: this.label(
        '开启后，当对话超过 20 轮或 28k Tokens 时将自动把早期轮次提炼为阶段记忆（保留近期 8 轮完整原文）。原始聊天记录完整保存在本地，可随时一键恢复原文。',
        'When enabled, turns beyond 20 rounds or 28k tokens are automatically summarized into memory blocks while keeping recent 8 turns verbatim. Local messages stay intact and restorable.'
      ),
      buttons: [
        { text: this.label('取消', 'Cancel'), color: '#61666B' },
        { text: this.label('确认开启', 'Enable'), color: '#2563EB' },
      ],
    }).then((res) => {
      if (res.index !== 1) return;
      const target = this.ensureActiveSessionForContextSettings();
      this.history = upsertConversation(this.history, setConversationAutoCompact(target, true));
      void this.save();
    }).catch(() => {});
  }

  private async runAutoCompactionBeforeSend(context: common.UIAbilityContext, sessionId: string, reply: NativeReply): Promise<void> {
    const initial = this.session(sessionId);
    if (!initial || initial.unloaded || initial.unreadable || this.compactionRunners.has(sessionId)) return;
    const targets = selectAutoNativeCompactionTargets(initial);
    if (targets.length === 0) return;
    await this.executeCompaction(context, initial, targets, false, reply);
  }

  private syncActiveCompactionProgress(): void {
    const id = this.history.activeId ?? '';
    this.activeCompactSessionId = this.compactionProgress.has(id) ? id : '';
    this.activeCompactProgress = this.compactionProgress.get(id) ?? null;
  }

  private compactionFailureLabel(reason?: NativeCompactionFailure): string {
    if (reason === 'truncated') return this.label('摘要被截断', 'Truncated summary');
    if (reason === 'incomplete') return this.label('模型未完整返回', 'Incomplete response');
    if (reason === 'invalid') return this.label('摘要正文无效', 'Invalid summary');
    if (reason === 'no_savings') return this.label('未节省上下文', 'No context savings');
    if (reason === 'changed') return this.label('对话或记忆已变化', 'Chat or memory changed');
    return this.label('整理请求失败', 'Compaction request failed');
  }

  private async executeCompaction(context: common.UIAbilityContext, initial: NativeConversation,
    targets: NativeCompactionTarget[], replaceRestored: boolean, reply?: NativeReply): Promise<void> {
    const sessionId = initial.id;
    const source = reply ? 'auto' : 'manual';
    const runner = new NativeCompactionRunner();
    const guard = new NativeCompactionCommitGuard(initial);
    const current = (): boolean => {
      const latest = this.session(sessionId);
      return !!latest && !this.deletingSessionIds.has(sessionId) && !reply?.stopped &&
        this.compactionRunners.get(sessionId) === runner && guard.matches(latest);
    };
    if (reply) reply.autoCompaction = runner;
    this.compactionRunners.set(sessionId, runner);
    const batch = util.generateRandomUUID(true).slice(0, 12);
    const before = inspectNativeContextStats(initial);
    void recordNativeFeedbackLog(context, 'info', 'context', 'Compaction started',
      `batch=${batch} mode=${source} blocks=${targets.length} ${nativeContextDiagnostics(before)}`);
    let outcome: NativeCompactionOutcome = { status: 'failed', succeeded: 0, failed: 0, total: targets.length };
    try {
      outcome = await runner.runTargets(
        this.compactionRequestConfig(), targets, source,
        (span: NativeCompactionSpan, target: NativeCompactionTarget): boolean => {
          const latest = this.session(sessionId);
          if (!latest || this.deletingSessionIds.has(sessionId) || reply?.stopped ||
            this.compactionRunners.get(sessionId) !== runner) return false;
          const next = guard.commit(latest, span, target, replaceRestored);
          if (!next) return false;
          this.history = upsertConversation(this.history, next);
          void this.save(context);
          return true;
        },
        (progress: NativeCompactionProgress): void => {
          this.compactionProgress.set(sessionId, progress);
          this.syncActiveCompactionProgress();
        },
        (beforeRoundIndex: number): NativeCompactionSpan[] =>
          resolveNativeRecentPreviousSummaries(this.session(sessionId), beforeRoundIndex),
        (file: NativeAttachment): Promise<string | null> => this.attachments.readTextForCompaction(context, file),
        (block: NativeCompactionBlockResult): void => {
          void recordNativeFeedbackLog(context, 'info', 'context', 'Compaction block',
            `batch=${batch} rounds=${block.start}-${block.end} status=${block.result} original=${block.original}` +
            ` summary=${block.summary} saved=${block.result === 'accepted' ? block.original - block.summary : 0}`);
        },
        current
      );
    } catch {
      // An unsuccessful automatic batch must not block the pending user request.
      outcome.failureReason = 'failed';
    } finally {
      if (reply) reply.autoCompaction = undefined;
      this.compactionRunners.delete(sessionId);
      this.compactionProgress.delete(sessionId);
      this.syncActiveCompactionProgress();
      const latest = this.session(sessionId);
      const after = inspectNativeContextStats(latest);
      const retained = outcome.total - outcome.succeeded;
      void recordNativeFeedbackLog(context, 'info', 'context', 'Compaction settled',
        `batch=${batch} status=${outcome.status} accepted=${outcome.succeeded} retained=${retained}` +
        ` delta=${before.estimatedProjectedTokens - after.estimatedProjectedTokens} ${nativeContextDiagnostics(after)}`);
      if (latest && !this.deletingSessionIds.has(sessionId) && (!runner.isAborted() || outcome.succeeded > 0)) {
        this.nextCompactionBatch.set(sessionId, batch);
      }
    }
    if (this.history.activeId !== sessionId || reply?.stopped || outcome.status === 'aborted') return;
    if (outcome.status === 'success') {
      if (!reply) this.toast(this.label(`已整理 ${outcome.succeeded} 段阶段记忆`, `Compacted ${outcome.succeeded} memory blocks`));
    } else {
      const retained = outcome.total - outcome.succeeded;
      const reason = this.compactionFailureLabel(outcome.failureReason);
      this.toast(this.label(`已整理 ${outcome.succeeded} 段，${retained} 段保留原文 · ${reason}`,
        `Compacted ${outcome.succeeded}, kept ${retained} verbatim · ${reason}`));
    }
  }

  private startManualCompaction(): void {
    const current = this.session();
    if (!current || current.unloaded || current.unreadable || this.compactionRunners.has(current.id)) return;
    const stats = inspectNativeContextStats(current);
    if (!stats.canManualCompact) return;
    if (stats.disabledCompactions.length > 0) {
      void this.getUIContext().getPromptAction().showDialog({
        title: this.label('重新压缩已恢复的对话？', 'Re-compact Restored Rounds?'),
        message: this.label(
          `当前有 ${stats.disabledCompactions.length} 段已恢复原文的旧记忆，仅替换新摘要成功覆盖的完整备份，其余保留。`,
          `${stats.disabledCompactions.length} restored blocks. Only backups fully covered by accepted summaries will be replaced.`
        ),
        buttons: [
          { text: this.label('取消', 'Cancel'), color: '#61666B' },
          { text: this.label('重新压缩', 'Compact'), color: '#2563EB' },
        ],
      }).then((res) => {
        if (res.index === 1) {
          void this.executeManualCompaction(current.id, true);
        }
      }).catch(() => {});
      return;
    }
    void this.executeManualCompaction(current.id, false);
  }

  private async executeManualCompaction(sessionId: string, purgeDisabled: boolean): Promise<void> {
    const current = this.session(sessionId);
    if (!current || this.compactionRunners.has(sessionId)) return;
    const targets: NativeCompactionTarget[] = selectBatchNativeCompactionTargets(current);
    if (targets.length === 0) return;
    await this.executeCompaction(this.host(), current, targets, purgeDisabled);
  }

  private stopActiveCompaction(): void {
    const id = this.history.activeId;
    if (!id) return;
    const runner = this.compactionRunners.get(id);
    if (runner) {
      runner.abort();
      this.toast(this.label('已停止整理记忆', 'Stopped memory compaction'));
    }
  }

  private copySessionHandoff(): void {
    const current = this.session();
    const text = buildNativeSessionHandoffText(current);
    if (!text) return;
    try {
      const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      void pasteboard.getSystemPasteboard().setData(data);
      this.toast(this.label('已复制接力记忆，可粘贴到新对话', 'Copied handoff memory'));
    } catch {
      this.toast(this.label('复制失败', 'Unable to copy'));
    }
  }

  private startSessionHandoffNewChat(): void {
    const current = this.session();
    const text = buildNativeSessionHandoffText(current);
    if (!text) return;
    this.contextSheetVisible = false;
    this.activate(null);
    this.draft = text;
    this.draftFiles = [];
    this.rememberCurrentDraft();
    this.scheduleDraftSave();
    this.syncContinuationState();
    this.toast(this.label('已带记忆开启新对话，可直接发送或补充提问', 'Handoff memory prefilled in new chat'));
  }

  private async exportSelectedSessionRounds(roundIndices: number[], asMarkdown: boolean, viaShare: boolean): Promise<void> {
    const current = this.session();
    if (!current || roundIndices.length === 0 || this.backupBusy) return;
    this.backupBusy = true;
    try {
      const context = this.host();
      if (asMarkdown) {
        const md = exportSelectedNativeRoundsMarkdown(current, roundIndices, this.settings.locale);
        const ok = await exportMarkdownDocument(context, current.title, md, viaShare, this.settings.locale);
        if (ok && !viaShare) {
          this.toast(this.label('已导出 Markdown 文件', 'Exported Markdown file'));
        }
      } else {
        const filtered = buildFilteredConversationForRounds(current, roundIndices, this.settings.locale);
        if (!filtered) return;
        if (viaShare) {
          await shareSessionWithSystemPanel(context, this.backup, filtered, this.settings.locale);
        } else {
          const saved = await this.backup.exportToPicker(context, [filtered], this.settings.locale);
          if (saved) {
            this.toast(this.label('已导出选段归档 (.zip)', 'Exported selected rounds (.zip)'));
          }
        }
      }
    } catch (err) {
      this.toast((err as Error).message || this.label('导出失败', 'Export failed'));
    } finally {
      this.backupBusy = false;
    }
  }

  private updateActiveCompactionSpan(spanId: string, summary: string): void {
    const current = this.session();
    if (!current) return;
    const res = updateNativeCompactionSummary(spanId, summary, current.compactions);
    if (res.count > 0) {
      this.history = upsertConversation(this.history, updateConversationCompactions(current, res.spans));
      void this.save();
      this.toast(this.label('已保存阶段记忆', 'Saved memory block'));
    }
  }

  private disableActiveCompactionSpan(spanId: string): void {
    const current = this.session();
    if (!current) return;
    const res = disableNativeCompactionSpan(spanId, current.compactions);
    if (res.count > 0) {
      this.history = upsertConversation(this.history, updateConversationCompactions(current, res.spans));
      void this.save();
      this.toast(this.label('已恢复该段原始对话上下文', 'Restored verbatim turns'));
    }
  }

  private undoDisabledCompactionSpans(): void {
    const current = this.session();
    if (!current) return;
    const res = enableDisabledNativeCompactionSpans(current.compactions);
    if (res.count > 0) {
      this.history = upsertConversation(this.history, updateConversationCompactions(current, res.spans));
      void this.save();
      this.toast(this.label('已重新启用阶段记忆', 'Re-enabled memory blocks'));
    }
  }

  private totalActiveCompactionCount(): number {
    let total = 0;
    for (const s of this.history.sessions) {
      for (const span of s.compactions ?? []) {
        if (span.disabled !== true) total += 1;
      }
    }
    return total;
  }

  private async disableAllCompactionsGlobally(): Promise<void> {
    if (this.backupBusy) return;
    this.backupBusy = true;
    try {
      await this.loadHistoryBodies();
      let disabledTotal = 0;
      const updatedSessions: NativeConversation[] = this.history.sessions.map(
        (s: NativeConversation): NativeConversation => {
          if (!s.compactions || s.compactions.length === 0) return s;
          const res = disableAllNativeCompactionSpans(s.compactions);
          if (res.count > 0) {
            disabledTotal += res.count;
            return updateConversationCompactions(s, res.spans);
          }
          return s;
        }
      );
      if (disabledTotal > 0) {
        this.history = { sessions: updatedSessions, activeId: this.history.activeId };
        await this.save();
        this.toast(this.label(`已停用 ${disabledTotal} 段压缩记忆`, `Restored ${disabledTotal} memory blocks`));
      }
    } finally {
      this.backupBusy = false;
      this.trimConversationCache();
    }
  }

  private compactedSpanEndingAt(messageId: string): NativeCompactionSpan | undefined {
    const current = this.session();
    const spans = current?.compactions;
    if (!current || !spans || spans.length === 0) return undefined;
    if (current !== this.cachedCompactionEndSession || spans !== this.cachedCompactionEndSpans) {
      this.cachedCompactionEndMap.clear();
      for (let i = 0; i < spans.length; i++) {
        const span = spans[i];
        if (span.disabled !== true && !this.cachedCompactionEndMap.has(span.endMessageId)) {
          this.cachedCompactionEndMap.set(span.endMessageId, span);
        }
      }
      this.cachedCompactionEndSession = current;
      this.cachedCompactionEndSpans = spans;
    }
    return this.cachedCompactionEndMap.get(messageId);
  }

  private canContinue(message: NativeConversationMessage): boolean {
    const path = this.messages();
    const session = this.session();
    const hasServerTools = !!message.readLinks?.length ||
      message.toolTimeline?.steps.some((step: NativeToolTimelineStep): boolean => step.type !== 'thinking' && step.type !== 'text');
    // A synthesis depends on private per-character calls that are not part of the visible branch.
    if (this.activeBinding()?.mode === 'creation_session' && message.creationStage !== 'director') return false;
    return !!session && path[path.length - 1]?.id === message.id && path[path.length - 2]?.role === 'user' &&
      message.canPrefill === true && message.stopReason !== 'refusal' && message.stopReason !== 'tool_use' &&
      !hasServerTools && nativeArchivedReplyTemplate(session, message.id) === undefined &&
      (message.status === 'stopped' || (message.status === 'done' && message.stopReason === 'max_tokens'));
  }

  private continueReply(message: NativeConversationMessage): void {
    const session = this.session();
    if (!session || !this.canModifyHistory() || this.reply(session.id) || !this.canContinue(message)) {
      return;
    }
    const config = this.requestConfig();
    config.model = config.model || message.model || 'deepseek-flash';
    config.thinking = message.thinking ?? config.thinking;
    config.search = message.search ?? config.search;
    config.requestTitle = !session.title;
    config.prefill = {
      text: message.content, reasoning: message.reasoning, thinkingSignature: message.thinkingSignature ?? '',
      blocks: message.prefillBlocks ??
        nativeReplyPrefillBlocks(message.content, message.reasoning, message.thinkingSignature ?? ''),
    };
    this.stopReadAloud();
    this.resumeReplyInPlace(session, message, config);
  }

  private resumeReplyInPlace(session: NativeConversation, message: NativeConversationMessage, config: NativeChatConfig): void {
    const reply: NativeReply = {
      sessionId: session.id, message, client: new NativeChatClient(), stopped: false, uploadingIds: [],
      attachmentBinding: this.settings.attachmentBinding,
    };
    const pending = this.streamMessage(reply, 'pending');
    pending.stopReason = undefined;
    pending.failure = undefined;
    const next = updateConversationMessage(session, pending, Date.now());
    const current = next.messages.find((item: NativeConversationMessage): boolean => item.id === pending.id);
    if (!current) {
      return;
    }
    reply.message = current;
    this.stopVoice();
    this.status = '';
    this.replies = [...this.replies, reply];
    this.syncReplyKeepAlive();
    this.history = upsertConversation(this.history, next);
    this.jumpToNewestMessages();
    reply.completion = this.receive(this.host(), config, next, reply);
  }

  private failedUploadReply(promptId: string): NativeConversationMessage | undefined {
    const path = this.messages();
    const tail = path[path.length - 1];
    return path[path.length - 2]?.id === promptId && tail?.role === 'assistant' && tail.status === 'error' &&
      tail.failure?.kind === 'upload' ? tail : undefined;
  }

  private messageUploadFailure(prompt: NativeConversationMessage, item: NativeAttachment): NativeFailedUpload | undefined {
    const failure = this.failedUploadReply(prompt.id)?.failure;
    if (!failure || (item.serverId && item.serverBinding === this.settings.attachmentBinding)) return undefined;
    if (failure.uploadFiles) return failure.uploadFiles.find((file: NativeFailedUpload): boolean => file.id === item.id);
    // Earlier native releases only persisted a reply-level error. Associate it only when one original can match.
    const unbound = prompt.files?.filter((file: NativeAttachment): boolean => file.local &&
      (!file.serverId || file.serverBinding !== this.settings.attachmentBinding)) ?? [];
    if (unbound.length !== 1 || unbound[0].id !== item.id) return undefined;
    const status = failure.status ?? Number(/HTTP\s+(\d{3})\b/.exec(failure.detail)?.[1] ?? 0);
    return { id: item.id, detail: failure.detail, retryable: status === 0 || status === 429 || status >= 500 };
  }

  private canRetryMessageUpload(prompt: NativeConversationMessage, item: NativeAttachment): boolean {
    if (!this.loaded || !this.canModifyHistory() || this.reply()) return false;
    const failure = this.failedUploadReply(prompt.id)?.failure;
    return !!failure && (failure.uploadFiles?.[0]?.retryable ?? true) &&
      this.messageUploadFailure(prompt, item)?.retryable === true;
  }

  private retryMessageUpload(prompt: NativeConversationMessage, file: NativeAttachment): void {
    const session = this.session();
    const failed = this.failedUploadReply(prompt.id);
    if (!session || !failed || !this.canRetryMessageUpload(prompt, file)) return;
    const config = this.requestConfig();
    if (!config.accountToken && (config.protocol !== 'anthropic' || !config.baseUrl || !config.apiKey)) {
      this.openSettings('account');
      return;
    }
    config.model = config.model || failed.model || 'deepseek-flash';
    config.thinking = failed.thinking ?? config.thinking;
    config.search = failed.search ?? config.search;
    config.requestTitle = !session.title;
    this.resumeReplyInPlace(session, failed, config);
  }

  private countFollowingRoundsAfter(messageId: string): number {
    const path = this.messages();
    const idx = path.findIndex((item: NativeConversationMessage): boolean => item.id === messageId);
    if (idx < 0 || idx >= path.length - 1) return 0;
    let userTurns = 0;
    for (let i = idx + 1; i < path.length; i++) {
      if (path[i].role === 'user') userTurns += 1;
    }
    return userTurns > 0 ? userTurns : 1;
  }

  private performRetry(message: NativeConversationMessage): void {
    const session = this.session();
    if (session && this.startReply(session, message.parentId)) {
      this.stopReadAloud();
    }
  }

  private retry(message: NativeConversationMessage): void {
    const session = this.session();
    if (!session) return;
    const followingRounds = this.countFollowingRoundsAfter(message.id);
    if (followingRounds <= 0) {
      this.performRetry(message);
      return;
    }
    const targetSessionId = session.id;
    void this.getUIContext().getPromptAction().showDialog({
      title: this.label('重新生成该历史回复？', 'Regenerate earlier reply?'),
      message: this.label(
        `该条回复下方还有 ${followingRounds} 轮后续对话。重新生成将创建新分支并暂时折叠后续内容（原剧情不会丢失，随时可点击消息下方的「< 1/2 >」切回原分支）。`,
        `There are ${followingRounds} later turn(s) below this reply. Regenerating creates a new branch and temporarily hides later turns (nothing is lost — tap "< 1/2 >" below the message anytime to switch back).`
      ),
      buttons: [
        { text: this.label('取消', 'Cancel'), color: '#61666B' },
        { text: this.label('继续重新生成', 'Regenerate'), color: '#2563EB' },
      ],
    }).then((res) => {
      if (res.index !== 1) return;
      if (this.session()?.id !== targetSessionId) return;
      this.performRetry(message);
    }).catch(() => {});
  }

  private openMessageEditor(message: NativeConversationMessage): void {
    if (this.reply() || !this.canModifyHistory()) return;
    this.editText = message.content;
    this.editorComposing = false;
    this.editorFocusPending = message.id;
    this.editId = message.id;
  }

  private closeMessageEditor(): void {
    if (this.editorKeyboardTimer >= 0) clearTimeout(this.editorKeyboardTimer);
    this.editorKeyboardTimer = -1;
    this.editId = '';
    this.editText = '';
    this.editorComposing = false;
    this.editorFocusPending = '';
    this.editorFocused = false;
  }

  private focusMessageEditor(id: string): void {
    if (this.editorFocusPending !== id) return;
    setTimeout(() => {
      if (!this.visible || this.editId !== id || this.editorFocusPending !== id) return;
      this.editorFocusPending = '';
      try {
        this.getUIContext().getFocusController().requestFocus('nuwa-message-editor');
      } catch {
        // The row can disappear if the author changes the visible branch.
        return;
      }
      this.editorKeyboardTimer = setTimeout(() => {
        this.editorKeyboardTimer = -1;
        if (this.visible && this.editId === id && this.editorFocused &&
          canIUse('SystemCapability.MiscServices.InputMethodFramework')) {
          // The input method attaches to the editor after its focus changes.
          void inputMethod.getController().showTextInput().catch(() => {});
        }
      }, 80);
    }, 0);
  }

  private canSendMessageEdit(message: NativeConversationMessage): boolean {
    return this.editId === message.id && this.canModifyHistory() && !this.reply() &&
      (!!this.editText.trim() || !!message.files?.length);
  }

  private editMessageKey(event: KeyEvent, message: NativeConversationMessage): boolean {
    if (event.type !== KeyType.Down || this.editorComposing) return false;
    if (event.keyCode === KeyCode.KEYCODE_ESCAPE) {
      this.closeMessageEditor();
      return true;
    }
    const enter = event.keyCode === KeyCode.KEYCODE_ENTER || event.keyCode === KeyCode.KEYCODE_NUMPAD_ENTER;
    if (!this.wide() || !enter) return false;
    if (event.getModifierKeyState?.(['Shift']) || event.getModifierKeyState?.(['Ctrl'])) {
      const selected = this.messageEditor.getSelection();
      const start = selected?.start ?? this.editText.length;
      const end = selected?.end ?? start;
      if (start !== end) this.messageEditor.deleteText({ start: Math.min(start, end), end: Math.max(start, end) });
      const caret = this.messageEditor.addText('\n', { offset: Math.min(start, end) });
      if (caret >= 0) this.messageEditor.caretPosition(caret);
    } else {
      this.edit(message);
    }
    return true;
  }

  private edit(message: NativeConversationMessage): void {
    const session = this.session();
    if (session && this.canSendMessageEdit(message)) {
      const edited = createConversationMessage('user', this.editText.trim(), '');
      edited.files = message.files;
      if (this.startReply(session, message.parentId, edited)) {
        this.closeMessageEditor();
        this.stopVoice();
        this.stopReadAloud();
      }
    }
  }

  private versions(message: NativeConversationMessage): NativeConversationMessage[] {
    const session = this.session();
    return session ? messageVersions(session, message.id) : [];
  }

  private version(message: NativeConversationMessage): number {
    return this.versions(message).findIndex((item: NativeConversationMessage): boolean => item.id === message.id);
  }

  private canChangeVersion(): boolean {
    return this.canModifyHistory() && !this.reply();
  }

  private changeVersion(message: NativeConversationMessage, offset: number): void {
    if (!this.canChangeVersion()) return;
    const session = this.session();
    const sibling = this.versions(message)[this.version(message) + offset];
    if (session && sibling) {
      const pathIndex = this.messagePath.findIndex((item: NativeConversationMessage): boolean => item.id === message.id);
      const listIndex = pathIndex - this.messageRange.start + Number(this.earlierCount > 0);
      const keepPosition = pathIndex >= this.messageRange.start && pathIndex < this.messageRange.end;
      const top = keepPosition ? this.scroller.getItemRect(listIndex).y : 0;
      const context = this.getUIContext();
      const controlsTop = keepPosition ? nativeBranchControlsTop(context, message.id) : undefined;
      this.branchScrollAnchor.cancel();
      this.cancelLatestScroll();
      this.closeMessageEditor();
      this.followLatest = false;
      this.closeSources();
      this.history = upsertConversation(this.history, selectMessageVersion(session, sibling.id));
      if (keepPosition && pathIndex >= this.messageRange.start && pathIndex < this.messageRange.end) {
        const targetIndex = pathIndex - this.messageRange.start + Number(this.earlierCount > 0);
        if (controlsTop === undefined) {
          this.restoreListPosition(targetIndex, top);
        } else {
          this.branchScrollAnchor.restore(context, this.scroller, sibling.id, targetIndex, controlsTop,
            (): boolean => this.visible && this.canChangeVersion() && this.history.activeId === session.id &&
              this.messagePath[pathIndex]?.id === sibling.id);
        }
      }
      void this.save();
    }
  }

  private hasMicrophonePermissionSync(): boolean {
    try {
      const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      const tokenId = info.appInfo.accessTokenId;
      const mic: Permissions = 'ohos.permission.MICROPHONE';
      return abilityAccessCtrl.createAtManager().checkAccessTokenSync(tokenId, mic) ===
        abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
    } catch {
      return true;
    }
  }

  private requestMicrophonePermissionForNextHold(): void {
    if (this.requestingMicPermission) return;
    this.requestingMicPermission = true;
    const mic: Permissions = 'ohos.permission.MICROPHONE';
    void abilityAccessCtrl.createAtManager().requestPermissionsFromUser(this.host(), [mic]).then((res) => {
      if (res.authResults[0] === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        // User already lifted finger to tap the system permission dialog; never auto-start recording.
        this.toast(this.label('已获得麦克风权限，请再次按住说话', 'Microphone permission granted. Hold to talk again.'));
      } else {
        this.toast(this.speechError('permission-denied', true));
      }
    }).catch(() => {
      this.toast(this.speechError('permission-denied', true));
    }).finally(() => {
      this.requestingMicPermission = false;
    });
  }

  private isHoldOverlayVisible(): boolean {
    return this.holdVoiceMode && (this.voiceInputPhase === 'starting' ||
      this.voiceInputPhase === 'recording' || this.voiceInputPhase === 'transcribing');
  }

  private clearHoldTouchTimer(): void {
    if (this.holdTouchTimer >= 0) {
      clearTimeout(this.holdTouchTimer);
      this.holdTouchTimer = -1;
    }
  }

  private startHoldRecognition(): boolean {
    if (this.recognitionId || !this.canModifyHistory() || this.reply() || !this.authenticated()) {
      return false;
    }
    if (!this.hasMicrophonePermissionSync()) {
      this.clearHoldTouchTimer();
      this.holdTouchTriggered = false;
      this.holdBarPressing = false;
      this.requestMicrophonePermissionForNextHold();
      return false;
    }
    if (this.inlineCameraOpen) {
      if (this.pendingInlinePhoto !== null) {
        this.commitInlineCapturedPhoto(this.pendingInlinePhoto, false);
      } else {
        this.closeInlineCamera(true);
      }
    }
    this.composerFocused = false;
    this.getUIContext().getFocusController().clearFocus();
    void inputMethod.getController().stopInputSession().catch((): void => {});
    this.holdVoiceMode = true;
    this.holdVoiceCanceling = false;
    this.recognitionId = util.generateRandomUUID(true);
    this.voiceInputPhase = 'starting';
    this.recognition.start(this.recognitionId, this.host(), this.speechOptions());
    return true;
  }

  private setHoldVoiceCanceling(canceling: boolean): void {
    if (!this.holdVoiceMode) {
      return;
    }
    if (this.holdVoiceCanceling !== canceling) {
      this.holdVoiceCanceling = canceling;
      triggerNativeHaptic('selection');
    }
  }

  private releaseHoldRecognition(): void {
    if (!this.holdVoiceMode) {
      return;
    }
    if (this.holdVoiceCanceling) {
      this.stopVoice();
      return;
    }
    if (this.recognitionId) {
      this.recognition.finish(this.recognitionId);
    } else {
      this.holdVoiceMode = false;
      this.holdVoiceCanceling = false;
    }
  }

  private handleComposerFieldHoldTouch(event: TouchEvent, inline: boolean): void {
    if (inline || this.wide() || !event.touches || event.touches.length === 0) {
      return;
    }
    const touch = event.touches[0];
    if (event.type === TouchType.Down) {
      this.clearHoldTouchTimer();
      this.holdTouchTriggered = false;
      if (this.composerFocused || !!this.draft || !!this.reply() || this.voiceInputPhase !== 'idle' ||
        !this.loaded || !this.canModifyHistory() || !this.authenticated()) {
        return;
      }
      this.holdTouchStartX = touch.windowX;
      this.holdTouchStartY = touch.windowY;
      this.holdTouchTimer = setTimeout((): void => {
        this.holdTouchTimer = -1;
        triggerNativeHaptic('medium');
        this.holdTouchTriggered = this.startHoldRecognition();
      }, 210);
    } else if (event.type === TouchType.Move) {
      if (this.holdTouchTriggered) {
        const dy = touch.windowY - this.holdTouchStartY;
        this.setHoldVoiceCanceling(dy < -62);
      } else if (this.holdTouchTimer >= 0) {
        const dx = touch.windowX - this.holdTouchStartX;
        const dy = touch.windowY - this.holdTouchStartY;
        if (dx * dx + dy * dy > 256) {
          this.clearHoldTouchTimer();
        }
      }
    } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
      this.clearHoldTouchTimer();
      if (this.holdTouchTriggered) {
        this.holdTouchTriggered = false;
        this.releaseHoldRecognition();
      }
    }
  }

  private handleVoiceButtonTouch(event: TouchEvent): void {
    if (!event.touches || event.touches.length === 0) {
      return;
    }
    const touch = event.touches[0];
    if (event.type === TouchType.Down) {
      this.clearHoldTouchTimer();
      this.holdTouchTriggered = false;
      this.holdTouchStartX = touch.windowX;
      this.holdTouchStartY = touch.windowY;
      if (!this.reply() && this.voiceInputPhase === 'idle' && this.canModifyHistory() && this.authenticated()) {
        this.holdTouchTimer = setTimeout((): void => {
          this.holdTouchTimer = -1;
          triggerNativeHaptic('medium');
          this.holdTouchTriggered = this.startHoldRecognition();
        }, 185);
      }
    } else if (event.type === TouchType.Move) {
      if (this.holdTouchTriggered) {
        const dy = touch.windowY - this.holdTouchStartY;
        this.setHoldVoiceCanceling(dy < -62);
      } else if (this.holdTouchTimer >= 0) {
        const dx = touch.windowX - this.holdTouchStartX;
        const dy = touch.windowY - this.holdTouchStartY;
        if (dx * dx + dy * dy > 484) {
          this.clearHoldTouchTimer();
        }
      }
    } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
      const wasHold = this.holdTouchTriggered;
      this.clearHoldTouchTimer();
      this.holdTouchTriggered = false;
      if (wasHold) {
        this.releaseHoldRecognition();
      } else if (event.type === TouchType.Up) {
        const dx = touch.windowX - this.holdTouchStartX;
        const dy = touch.windowY - this.holdTouchStartY;
        if (dx * dx + dy * dy <= 576) {
          // Single-tap: collapse keyboard and enter "按住说话" bar mode
          triggerNativeHaptic('selection');
          this.composerFocused = false;
          this.getUIContext().getFocusController().clearFocus();
          void inputMethod.getController().stopInputSession().catch((): void => {});
          if (this.inlineCameraOpen) {
            if (this.pendingInlinePhoto !== null) {
              this.commitInlineCapturedPhoto(this.pendingInlinePhoto, false);
            } else {
              this.closeInlineCamera(true);
            }
          }
          this.getUIContext().animateTo({ curve: nativeSpringCurve(0.24, 0.86) }, () => {
            this.holdBarMode = true;
          });
        }
      }
    }
  }

  private handleHoldBarTouch(event: TouchEvent): void {
    if (this.reply() || !event.touches || event.touches.length === 0) {
      return;
    }
    const touch = event.touches[0];
    if (event.type === TouchType.Down) {
      if (this.voiceInputPhase === 'transcribing' || !this.canModifyHistory() || !this.authenticated()) {
        return;
      }
      this.holdTouchStartY = touch.windowY;
      triggerNativeHaptic('medium');
      this.holdBarPressing = this.startHoldRecognition();
    } else if (event.type === TouchType.Move) {
      if (this.holdBarPressing && this.holdVoiceMode) {
        const dy = touch.windowY - this.holdTouchStartY;
        this.setHoldVoiceCanceling(dy < -62);
      }
    } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
      if (this.holdBarPressing) {
        this.holdBarPressing = false;
        this.releaseHoldRecognition();
      }
    }
  }

  private exitHoldBarAndFocusKeyboard(): void {
    triggerNativeHaptic('selection');
    this.getUIContext().animateTo({ curve: nativeSpringCurve(0.24, 0.86) }, () => {
      this.holdBarMode = false;
    });
    setTimeout((): void => {
      this.getUIContext().getFocusController().requestFocus('nuwa-composer');
    }, 60);
  }

  private startRecordingClock(): void {
    this.stopRecordingClock();
    const started = Date.now();
    this.recordingTimer = setInterval(() => {
      this.recordingSeconds = Math.floor((Date.now() - started) / 1000);
    }, 1000);
  }

  private stopRecordingClock(): void {
    if (this.recordingTimer >= 0) {
      clearInterval(this.recordingTimer);
      this.recordingTimer = -1;
    }
    this.recordingSeconds = 0;
    this.voiceLevel = 0;
  }

  private stopVoice(): void {
    this.clearHoldTouchTimer();
    this.holdTouchTriggered = false;
    this.holdVoiceMode = false;
    this.holdVoiceCanceling = false;
    this.recognitionId = '';
    this.voiceInputPhase = 'idle';
    this.stopRecordingClock();
    this.recognition.cancel();
    this.stopReadAloud();
  }

  private stopReadAloud(): void {
    this.readingId = '';
    this.readingState = 'idle';
    this.speaker.stop();
  }

  private readMessage(message: NativeConversationMessage): void {
    const text = this.assistantResponseText(message);
    if (!text) return;
    const active = this.readingId === message.id;
    this.speaker.stop();
    this.readingId = active ? '' : message.id;
    this.readingState = active ? 'idle' : 'loading';
    if (this.readingId) {
      this.speaker.speak(message.id, text, this.settings.locale, this.speechOptions(), this.host());
    }
  }

  private speechOptions(): HarmonySpeechOptions {
    return {
      engine: this.settings.speechEngine, voice: this.settings.speechVoice,
      apiKey: this.settings.apiKey, baseUrl: this.settings.baseUrl,
      accountActive: !!this.accountToken(), locale: this.settings.locale,
    };
  }

  private speechError(code: string | undefined, recognition: boolean): string {
    switch (code) {
      case 'permission-denied': return this.label('无法使用麦克风，请在系统设置中允许麦克风权限',
        'Microphone access is blocked. Please allow microphone permission in system settings.');
      case 'key-required': return this.label('云端语音需要可用的 API Key', 'Cloud speech requires a supported API Key');
      case 'unauthorized': return this.label('API Key 无效或已被删除，请更换后重试', 'The API Key is invalid. Replace it and try again.');
      case 'quota': return this.label('账户余额不足，请充值后重试', 'Insufficient account balance. Top up and try again.');
      case 'rate-limited': return this.label('请求过于频繁，请稍后再试', 'Too many requests. Try again later.');
      case 'network': return this.label('网络异常，请检查你的网络状况', 'Check your network connection and try again.');
      default: return recognition ? this.label('语音识别暂不可用', 'Speech recognition is unavailable') :
        this.label('朗读暂不可用', 'Read-aloud is unavailable');
    }
  }

  private toggleSpeaker(): void {
    const wasReading = !!this.readingId;
    if (wasReading) this.stopReadAloud();
    const muted = wasReading || !this.settings.ttsMuted;
    this.settings.ttsMuted = muted;
    void this.saveSettings();
    if (wasReading) return;
    this.toast(muted ? this.label('已静音朗读', "Read-aloud muted") : this.label('已取消朗读静音', "Read-aloud unmuted"));
  }

  private speakerAccessibilityLabel(): string {
    if (this.readingId) return this.label('停止朗读', 'Stop reading');
    return this.settings.ttsMuted ? this.label('已取消朗读静音', 'Read-aloud unmuted') :
      this.label('已静音朗读', 'Read-aloud muted');
  }

  private compact(): boolean {
    return this.viewportWidth <= 340;
  }

  private wide(): boolean {
    return this.viewportWidth >= 768;
  }

  private fontPreferenceScale(): number {
    if (this.settings.followSystemFontSize) {
      const s = Number.isFinite(this.systemFontScale) && this.systemFontScale > 0 ? this.systemFontScale : 1.0;
      return Math.max(0.80, Math.min(1.45, s));
    }
    return this.settings.chatFontSize / 16;
  }

  private appFontScale(): number {
    return this.fontPreferenceScale() * (this.compact() ? 13 / 16 : 1);
  }

  private appFontSize(size: number): number {
    return size * this.appFontScale();
  }

  private composerFieldMinHeight(inline: boolean): number {
    if (inline) return 10 + this.appFontSize(20);
    return 12 + this.appFontSize(this.viewportWidth < 440 ? 30 : 48);
  }

  private composerFieldMaxHeight(inline: boolean): number {
    if (inline) return 54;
    if (this.wide()) return 336;
    // Reserve the tool row and attachment strip inside the keyboard-resized composer.
    const controlsHeight = 58 + (this.draftFiles.length ? 76 : 0);
    return Math.max(this.composerFieldMinHeight(false),
      Math.min(336, Math.max(120, this.viewportHeight - 120) - controlsHeight));
  }

  private desktopSourcesWidth(): number {
    return Math.min(390, this.viewportWidth / 2 - 64);
  }

  private composerToggleLabelsFit(): boolean {
    if (this.compact() || this.composerToggleWidth <= 0) return false;
    const ui = this.getUIContext();
    const measure = ui.getMeasureUtils();
    const thinkingWidth = measure.measureText({ textContent: this.label('深度思考', 'DeepThink'),
      fontSize: this.appFontSize(13), fontWeight: FontWeight.Medium });
    const searchWidth = measure.measureText({ textContent: this.label('智能搜索', 'Search'),
      fontSize: this.appFontSize(13), fontWeight: FontWeight.Medium });
    const controlsWidth = 2 * (14 + 5 + 22 + 2) + 10;
    return ui.px2vp(thinkingWidth + searchWidth) + controlsWidth <= this.composerToggleWidth;
  }

  private setDesktopSidebar(collapsed: boolean): void {
    this.settings.desktopSidebarCollapsed = collapsed;
    if (collapsed) {
      this.finishSidebarRename(this.renamingId, this.renameText);
      this.changeSidebarQuery('');
      this.resetSidebarWindow();
      this.resetSelection();
      this.getUIContext().getFocusController().clearFocus();
    } else {
      void this.refreshBalance();
    }
    void this.saveSettings();
  }

  private desktopSidebarWidth(): number {
    return this.viewportWidth < 960 ? 236 : SIDEBAR_DESKTOP_WIDTH;
  }

  private drawerWidth(): number {
    return Math.min(this.viewportWidth * 0.82, 310);
  }

  private drawerProgress(offset: number = this.drawerDrag): number {
    return this.wide() ? 0 : Math.max(0, Math.min(1, (this.drawerOpen ? 1 : 0) + offset / this.drawerWidth()));
  }

  private canPanDrawer(): boolean {
    return !this.wide() && this.authenticated() && !this.settingsVisible && !this.contextSheetVisible &&
      !this.editId && !this.renamingId && !this.authorizing &&
      !this.imagePreview && !this.shareImportVisible && !this.sourcePanelEntry && !this.migrationPromptVisible &&
      !this.migrationChoice && !this.deleteNotice && !this.updateNotice && !this.chatLinkUrl;
  }

  private startDrawerPan(event: GestureEvent): void {
    this.drawerPanStartedAt = undefined;
    if (!this.canPanDrawer() || Math.abs(event.offsetX) <= Math.abs(event.offsetY) * 1.25 ||
      (this.drawerOpen ? event.offsetX >= 0 : event.offsetX <= 0)) return;
    this.drawerPanStartedAt = this.drawerTouchDownAt || event.timestamp;
  }

  private finishDrawerPan(event?: GestureEvent): void {
    const startedAt = this.drawerPanStartedAt;
    this.drawerPanStartedAt = undefined;
    if (event && startedAt !== undefined && this.canPanDrawer()) {
      // The release can extend past the last rendered frame. Use its actual position and time.
      const velocity = event.offsetX / Math.max(1, (event.timestamp - startedAt) / 1000000);
      const progress = this.drawerProgress(event.offsetX);
      const open = this.drawerOpen ? progress >= 0.72 && velocity >= -0.4 : progress > 0.28 || velocity > 0.4;
      if (open !== this.drawerOpen) {
        this.setDrawer(open);
        return;
      }
    }
    if (this.drawerDrag !== 0) {
      this.getUIContext().animateTo({ curve: nativeDrawerSpringCurve() }, () => { this.drawerDrag = 0; });
    }
  }

  @Builder
  private iconButton(icon: Resource, label: string, action: () => void, size: number = 34,
    iconSize: number = 20, color: ResourceColor = $r('app.color.native_chat_primary'),
    background: ResourceColor = Color.Transparent, enabled: () => boolean = () => true) {
    Button({ type: ButtonType.Circle }) {
      Image(icon).width(iconSize).height(iconSize).colorFilter(nativeIconTint(color)).draggable(false)
    }
    .width(size).height(size).padding(0).backgroundColor(background)
    .clickEffect(NATIVE_ICON_CLICK_EFFECT)
    .enabled(enabled()).accessibilityText(label).onClick(action)
  }

  @Builder
  private symbolIconButton(symbol: Resource, label: string, action: () => void, size: number = 34,
    symbolSize: number = 18, color: ResourceColor = $r('app.color.native_chat_primary'),
    background: ResourceColor = Color.Transparent, enabled: () => boolean = () => true) {
    Button({ type: ButtonType.Circle }) {
      SymbolGlyph(symbol).fontSize(symbolSize).fontWeight(FontWeight.Medium).fontColor([color])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
    }
    .width(size).height(size).padding(0).backgroundColor(background)
    .clickEffect(NATIVE_ICON_CLICK_EFFECT)
    .enabled(enabled()).accessibilityText(label).onClick(action)
  }

  private scrollActiveChatToTop(): void {
    this.followLatest = false;
    if (this.earlierCount > 0 || this.customWindowStart >= 0) {
      this.rangeFromTop = true;
      this.customWindowStart = -1;
      this.customWindowEnd = -1;
      this.messageLimit = CHAT_PAGE_SIZE;
      this.updateMessageWindow();
      this.restoreListPosition(0, 0);
      return;
    }
    this.startSmoothScroll('top');
  }

  @Builder
  private activeChatTitleMenu() {
    Menu() {
      MenuItem(this.sidebarMenuSymbolLabel($r('sys.symbol.slider_horizontal_2'),
        this.label('会话设置', 'Chat settings')))
        .onClick(() => {
          triggerNativeHaptic('selection');
          this.openContextSheet();
        })
      MenuItem(this.sidebarMenuLabel(
        this.settings.ttsMuted && !this.readingId ? $r('app.media.native_speaker') : $r('app.media.native_muted'),
        this.readingId
          ? this.label('停止朗读', 'Stop reading')
          : (this.settings.ttsMuted
            ? this.label('开启自动语音朗读', 'Enable auto voice readout')
            : this.label('静音自动语音朗读', 'Mute auto voice readout'))
      ))
        .onClick(() => {
          triggerNativeHaptic('selection');
          this.toggleSpeaker();
        })
      MenuItem(this.sidebarMenuSymbolLabel($r('sys.symbol.share'), this.label('分享对话', 'Share chat')))
        .enabled(this.messages().length > 0 && !this.backupBusy)
        .onClick(() => {
          triggerNativeHaptic('light');
          void this.shareActiveSession();
        })
      if (this.history.activeId !== null) {
        MenuItem(this.sidebarMenuLabel($r('app.media.native_pin'),
          this.session()?.pinnedAt ? this.label('取消置顶', 'Unpin') : this.label('置顶对话', 'Pin')))
          .enabled(this.canEditSidebarMetadata(this.history.activeId))
          .onClick(() => {
            if (!this.history.activeId) return;
            triggerNativeHaptic('selection');
            void this.pinSidebarSession(this.history.activeId);
          })
      }
      if (this.messages().length > 0) {
        MenuItem(this.sidebarMenuSymbolLabel($r('sys.symbol.chevron_up'), this.label('回到顶部', 'Scroll to top')))
          .onClick(() => {
            this.scrollActiveChatToTop();
          })
      }
    }
    .constraintSize({ minWidth: SIDEBAR_MENU_WIDTH })
  }

  @Builder
  private staggeredMenuButton(size: number, label: string, action: () => void) {
    Button({ type: ButtonType.Circle }) {
      Column({ space: 4.5 }) {
        Row()
          .width(size <= 32 ? 12 : 16)
          .height(1.8)
          .borderRadius(1)
          .backgroundColor($r('app.color.native_chat_primary'))
        Row()
          .width(size <= 32 ? 7.5 : 10)
          .height(1.8)
          .borderRadius(1)
          .backgroundColor($r('app.color.native_chat_primary'))
      }
      .alignItems(HorizontalAlign.Start)
    }
    .width(size)
    .height(size)
    .padding(0)
    .backgroundColor(Color.Transparent)
    .clickEffect(NATIVE_ICON_CLICK_EFFECT)
    .accessibilityText(label)
    .onClick(action)
  }

  private shouldShowContextRing(): boolean {
    if (this.activeBinding()?.mode === 'character_chat') return false;
    const stats = this.activeContextStats();
    const isCompacting = this.activeCompactSessionId === (this.history.activeId ?? '') &&
      this.activeCompactProgress !== null;
    return stats.totalRounds >= 1 || stats.activeCompactions.length > 0 ||
      isCompacting || this.currentSessionAutoCompact();
  }

  @Builder
  private contextRingButton(size: number) {
    Button({ type: ButtonType.Circle }) {
      if (this.activeCompactSessionId === (this.history.activeId ?? '') && this.activeCompactProgress !== null) {
        LoadingProgress()
          .width(size <= 30 ? 14 : 18)
          .height(size <= 30 ? 14 : 18)
          .color($r('app.color.native_chat_blue'))
      } else {
        Progress({
          value: Math.max(14, Math.min(100, Math.round(this.activeContextStats().pressure * 100))),
          total: 100,
          type: ProgressType.Ring,
        })
          .width(size <= 30 ? 14 : 17)
          .height(size <= 30 ? 14 : 17)
          .color(nativeContextStatusColor(this.activeContextStats().pressure, this.currentSessionAutoCompact()))
          .backgroundColor('#40808080')
          .style({ strokeWidth: 2.5 })
      }
    }
    .width(size)
    .height(size)
    .padding(0)
    .backgroundColor(Color.Transparent)
    .clickEffect(NATIVE_ICON_CLICK_EFFECT)
    .accessibilityText(this.label('上下文记忆', 'Context Memory'))
    .onClick(() => {
      triggerNativeHaptic('light');
      this.openContextSheet();
    })
  }

  @Builder
  private desktopHeader() {
    Row({ space: 10 }) {
      if (this.settings.desktopSidebarCollapsed) {
        Row() {
          this.staggeredMenuButton(
            42,
            this.label('展开侧边栏', 'Open sidebar'),
            () => {
              triggerNativeHaptic('light');
              this.setDesktopSidebar(false);
            }
          )
        }
        .borderRadius(999)
        .attributeModifier(this.headerCapsuleModifier)
      }

      if (this.activeCharacter() && !this.isPushingUpNewChat) {
        Row({ space: 10 }) {
          NativeCharacterAvatar({
            avatarPreset: this.activeCharacter()!.avatarPreset,
            avatarUri: this.activeCharacter()!.avatarUri ?? '',
            characterName: this.activeCharacter()!.name,
            avatarSize: 30,
            onAvatarClick: (): void => {
              const ch = this.activeCharacter();
              if (ch) this.openCharacterStudio(ch.id, false);
            },
          })
          Column({ space: 1 }) {
            Text(this.activeCharacter()!.name)
              .fontSize(this.appFontSize(15.5))
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.native_chat_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            if (this.reply()) {
              Text(this.label('对方正在输入…', 'Typing…'))
                .fontSize(this.appFontSize(11.5))
                .fontColor($r('app.color.native_chat_blue_text'))
                .maxLines(1)
            }
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          .onClick(() => {
            const ch = this.activeCharacter();
            if (ch) this.openCharacterStudio(ch.id, false);
          })
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)
      } else if (this.history.activeId !== null && (this.messages().length > 0 || this.isPushingUpNewChat)) {
        Text(this.isPushingUpNewChat ? this.frozenOutgoingTitle : (this.session()?.title || this.label('新对话', 'New chat')))
          .fontSize(this.appFontSize(16))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.native_chat_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
          .padding({ left: 4, right: 10, top: 8, bottom: 8 })
          .translate({ y: this.isPushingUpNewChat ? -20 * this.pushUpProgress : 0 })
          .opacity(this.isPushingUpNewChat ? Math.max(0, Math.min(1, 1 - this.pushUpProgress * 2.2)) : 1)
          .onClick(() => {
            const grp = this.activeCreationGroup();
            if (grp) {
              this.openProjectStudio(grp.id);
            } else {
              this.titlePressed();
            }
          })
          .bindContextMenu(this.activeChatTitleMenu(), ResponseType.LongPress)
      } else {
        Blank().layoutWeight(1)
      }

      Row({ space: 2 }) {
        if (this.shouldShowContextRing() && !this.isPushingUpNewChat) {
          Row() {
            this.contextRingButton(36)
          }
          .transition(nativeActionButtonTransition())
        }
        this.iconButton(
          this.settings.ttsMuted && !this.readingId ? $r('app.media.native_muted') : $r('app.media.native_speaker'),
          this.speakerAccessibilityLabel(),
          () => {
            triggerNativeHaptic('selection');
            this.toggleSpeaker();
          },
          36
        )
        if (this.history.activeId !== null && this.messages().length > 0 && !this.isPushingUpNewChat) {
          Row() {
            this.symbolIconButton($r('sys.symbol.share'), this.label('分享对话', 'Share chat'),
              () => { void this.shareActiveSession(); }, 36, 18)
          }
          .transition(nativeActionButtonTransition())
        }
        if (!this.activeCharacter()) {
          this.iconButton($r('app.media.native_new_chat'), this.label('开启新对话', 'New chat'),
            () => {
              triggerNativeHaptic('light');
              this.triggerPushUpNewChat(0);
            }, 36)
        }
      }
      .height(42)
      .padding({ left: 4, right: 4 })
      .borderRadius(999)
      .attributeModifier(this.headerCapsuleModifier)
    }
    .width('100%').height(60).padding({ left: 18, right: 18, top: 8 })
  }

  @Builder
  private header() {
    Row({ space: 10 }) {
      Row() {
        this.staggeredMenuButton(
          this.compact() ? 30 : 42,
          this.label('展开侧边栏', 'Open sidebar'),
          () => {
            triggerNativeHaptic('light');
            this.setDrawer(true);
          }
        )
      }
      .borderRadius(999)
      .attributeModifier(this.headerCapsuleModifier)

      if (this.activeCharacter() && !this.isPushingUpNewChat) {
        Row({ space: 8 }) {
          NativeCharacterAvatar({
            avatarPreset: this.activeCharacter()!.avatarPreset,
            avatarUri: this.activeCharacter()!.avatarUri ?? '',
            characterName: this.activeCharacter()!.name,
            avatarSize: this.compact() ? 24 : 30,
            onAvatarClick: (): void => {
              const ch = this.activeCharacter();
              if (ch) this.openCharacterStudio(ch.id, false);
            },
          })
          Column({ space: 1 }) {
            Text(this.activeCharacter()!.name)
              .fontSize(this.appFontSize(this.compact() ? 14 : 16))
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.native_chat_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            if (this.reply()) {
              Text(this.label('对方正在输入…', 'Typing…'))
                .fontSize(this.appFontSize(11))
                .fontColor($r('app.color.native_chat_blue_text'))
                .maxLines(1)
            }
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          .onClick(() => {
            const ch = this.activeCharacter();
            if (ch) this.openCharacterStudio(ch.id, false);
          })
        }
        .layoutWeight(1)
        .alignItems(VerticalAlign.Center)
      } else if (this.history.activeId !== null && (this.messages().length > 0 || this.isPushingUpNewChat)) {
        Text(this.isPushingUpNewChat ? this.frozenOutgoingTitle : (this.session()?.title || this.label('新对话', 'New chat')))
          .fontSize(this.appFontSize(this.compact() ? 14 : 16.5))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.native_chat_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
          .padding({ top: 6, bottom: 6 })
          .translate({ y: this.isPushingUpNewChat ? -20 * this.pushUpProgress : 0 })
          .opacity(this.isPushingUpNewChat ? Math.max(0, Math.min(1, 1 - this.pushUpProgress * 2.2)) : 1)
          .onClick(() => {
            const grp = this.activeCreationGroup();
            if (grp) {
              this.openProjectStudio(grp.id);
            } else {
              this.titlePressed();
            }
          })
          .bindContextMenu(this.activeChatTitleMenu(), ResponseType.LongPress)
      } else {
        Blank().layoutWeight(1)
      }

      Row({ space: 2 }) {
        if (this.shouldShowContextRing() && !this.isPushingUpNewChat) {
          Row() {
            this.contextRingButton(this.compact() ? 26 : 36)
          }
          .transition(nativeActionButtonTransition())
        }
        this.iconButton(
          this.settings.ttsMuted && !this.readingId ? $r('app.media.native_muted') : $r('app.media.native_speaker'),
          this.speakerAccessibilityLabel(),
          () => {
            triggerNativeHaptic('selection');
            this.toggleSpeaker();
          },
          this.compact() ? 26 : 36
        )
        if (!this.activeCharacter()) {
          this.iconButton($r('app.media.native_new_chat'), this.label('开启新对话', 'New chat'),
            () => {
              triggerNativeHaptic('light');
              this.triggerPushUpNewChat(0);
            }, this.compact() ? 26 : 36)
        }
      }
      .height(this.compact() ? 30 : 42)
      .padding({ left: 4, right: 4 })
      .borderRadius(999)
      .attributeModifier(this.headerCapsuleModifier)
    }
    .width('100%').height(this.compact() ? 40 : 58)
    .padding({ left: this.compact() ? 8 : 16, right: this.compact() ? 8 : 16, top: 4 })
  }

  @Builder
  private welcome(flex: boolean = true) {
    Column({ space: this.compact() ? 6 : 16 }) {
      Image($r('app.media.native_welcome_logo'))
        .width(this.compact() ? 34 : this.wide() && this.viewportHeight <= 500 ? 42 : 52)
        .height(this.compact() ? 34 : this.wide() && this.viewportHeight <= 500 ? 42 : 52)
        .borderRadius(this.compact() ? 10 : 14).shadow({ radius: 14, color: '#14000000', offsetY: 4 })
        .draggable(false).accessibilityText('Nuwa')
      Text(this.label('你好，让我们开始聊天吧', "Hi, let's start chatting"))
        .fontSize(this.appFontSize(this.compact() ? 14 : this.wide() && this.viewportHeight <= 500 ? 18 : 20))
        .lineHeight(this.compact() ? 18 : this.wide() && this.viewportHeight <= 500 ? 24 : 28)
        .fontWeight(600).textAlign(TextAlign.Center)
        .fontColor($r('app.color.native_chat_primary'))
    }
    .width('100%').layoutWeight(flex ? 1 : 0)
    .justifyContent(this.compact() ? FlexAlign.End : FlexAlign.Center)
    .padding({ bottom: this.compact() ? 6 : 0 })
  }

  @Builder
  private composerTooltipContent(toggle: ComposerToggle) {
    Text(toggle === 'thinking' ? this.label('先思考后回答，解决推理问题',
      'Think before responding to solve reasoning problems') :
      this.label('按需搜索网页', 'Search the web when necessary'))
      .fontSize(this.appFontSize(12)).lineHeight(this.appFontSize(18))
      .fontColor($r('app.color.native_composer_tooltip_text'))
      .padding({ left: 8, right: 8, top: 4, bottom: 4 })
      .hitTestBehavior(HitTestMode.None)
  }

  private dismissComposerTooltip(): void {
    this.hoveredComposerToggle = undefined;
    if (this.composerTooltipTimer >= 0) {
      clearTimeout(this.composerTooltipTimer);
      this.composerTooltipTimer = -1;
    }
    if (this.composerTooltip) this.composerTooltip = undefined;
  }

  private hoverComposerToggle(toggle: ComposerToggle, hovered: boolean): void {
    if (!hovered) {
      if (this.hoveredComposerToggle === toggle) this.dismissComposerTooltip();
      return;
    }
    if (!this.wide() || !this.visible || this.settingsVisible || this.hoveredComposerToggle === toggle) return;
    this.dismissComposerTooltip();
    this.hoveredComposerToggle = toggle;
    this.composerTooltipTimer = setTimeout((): void => {
      this.composerTooltipTimer = -1;
      this.composerTooltip = toggle;
    }, 100);
  }

  @Builder
  private togglePill(toggle: ComposerToggle, icon: Resource, label: () => string, active: () => boolean, change: () => void) {
    Button({ type: ButtonType.Capsule }) {
      Row({ space: 5 }) {
        Image(icon).width(15).height(15).colorFilter(nativeIconTint(active() ? $r('app.color.native_chat_blue_text') :
          $r('app.color.native_chat_primary'))).draggable(false)
        if (this.composerToggleLabelsFit()) {
          Text(label()).fontSize(this.appFontSize(13)).fontWeight(FontWeight.Medium).fontColor(active() ?
            $r('app.color.native_chat_blue_text') : $r('app.color.native_chat_primary'))
        }
      }
    }
    .height(this.compact() ? 26 : 31).padding({ left: this.compact() ? 8 : 10.5, right: this.compact() ? 8 : 10.5 })
    .backgroundColor(active() ? $r('app.color.native_chat_selected') : Color.Transparent)
    .border({ width: 0.9, color: active() ? '#4D3964FE' : $r('app.color.native_chat_stroke') })
    .animation({ curve: nativeSpringCurve(0.26, 0.82) })
    .clickEffect(NATIVE_PILL_CLICK_EFFECT)
    .accessibilityText(label()).accessibilitySelected(active()).onClick(() => {
      triggerNativeHaptic('selection');
      this.getUIContext().animateTo({ curve: nativeSpringCurve(0.26, 0.80) }, () => {
        change();
      });
    })
    .onHover((hovered: boolean): void => { this.hoverComposerToggle(toggle, hovered); })
    .bindPopup(this.composerTooltip === toggle, {
      builder: () => { this.composerTooltipContent(toggle); },
      placement: Placement.Top, targetSpace: 4, enableArrow: false, mask: false,
      autoCancel: false, focusable: false, radius: 10,
      popupColor: $r('app.color.native_composer_tooltip_bg'), backgroundBlurStyle: BlurStyle.NONE,
    })
  }

  @Builder
  private keyboardCircleGlyph() {
    Column({ space: 2.0 }) {
      Row({ space: 2.0 }) {
        Circle().width(1.9).height(1.9).fill($r('app.color.native_chat_primary'))
        Circle().width(1.9).height(1.9).fill($r('app.color.native_chat_primary'))
        Circle().width(1.9).height(1.9).fill($r('app.color.native_chat_primary'))
        Circle().width(1.9).height(1.9).fill($r('app.color.native_chat_primary'))
      }
      Row({ space: 2.0 }) {
        Circle().width(1.9).height(1.9).fill($r('app.color.native_chat_primary'))
        Circle().width(1.9).height(1.9).fill($r('app.color.native_chat_primary'))
        Circle().width(1.9).height(1.9).fill($r('app.color.native_chat_primary'))
        Circle().width(1.9).height(1.9).fill($r('app.color.native_chat_primary'))
      }
      Row()
        .width(7.8)
        .height(1.5)
        .borderRadius(1)
        .backgroundColor($r('app.color.native_chat_primary'))
        .margin({ top: 0.6 })
    }
    .width(23.5)
    .height(23.5)
    .borderRadius(999)
    .border({ width: 1.65, color: $r('app.color.native_chat_primary') })
    .alignItems(HorizontalAlign.Center)
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  private voiceButton() {
    if (this.holdBarMode && !this.compact()) {
      Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.TEXTUAL }) {
        this.keyboardCircleGlyph()
      }
      .width(30)
      .height(30)
      .padding(0)
      .backgroundColor(Color.Transparent)
      .clickEffect(NATIVE_ICON_CLICK_EFFECT)
      .accessibilityText(this.label('切换键盘输入', 'Switch to keyboard'))
      .onClick(() => {
        this.exitHoldBarAndFocusKeyboard();
      })
    } else {
      Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.TEXTUAL }) {
        Image($r('app.media.native_voice')).width(this.compact() ? 22 : 28).height(this.compact() ? 22 : 28)
          .colorFilter(nativeIconTint(this.reply() ? $r('app.color.native_chat_secondary') : $r('app.color.native_chat_primary'))).draggable(false)
      }
      .width(this.compact() ? 26 : 30).height(this.compact() ? 26 : 30).padding(0)
      .backgroundColor(Color.Transparent)
      .clickEffect(NATIVE_ICON_CLICK_EFFECT)
      .accessibilityText(this.label('语音输入，单击切换按住说话，长按直接说话发送', 'Voice input, tap for Hold-to-Talk, hold to speak'))
      .onTouch((event: TouchEvent) => { this.handleVoiceButtonTouch(event); })
    }
  }

  private attachmentPreview(item: NativeAttachment): string {
    if (!item.isImage) {
      return '';
    }
    if (!item.local || item.archiveId) {
      const session = this.session();
      return session ? importedAttachmentPreview(session, item, this.host()) : '';
    }
    try {
      return this.attachments.previewUri(this.host(), item);
    } catch {
      return '';
    }
  }

  private async openAttachment(item: NativeAttachment): Promise<void> {
    const image = this.attachmentPreview(item);
    if (image) {
      this.showAttachmentPreview(item, image);
      return;
    }
    const context = this.host();
    const session = this.session();
    if (item.isImage) {
      const sessionId = this.history.activeId;
      let generated = '';
      if (session && (!item.local || item.archiveId)) {
        generated = await resolveImportedAttachmentPreview(context, session, item);
      } else if (item.local && item.mimeType === 'image/avif') {
        generated = await this.attachments.resolveAvifPreview(context, item);
      }
      if (this.history.activeId !== sessionId || this.imagePreview || this.chatLinkUrl) return;
      if (generated) {
        this.showAttachmentPreview(item, generated);
        return;
      }
    }
    const uri = this.attachments.originalUri(context, item) ||
      (session ? importedAttachmentOriginalUri(context, session, item) : '');
    if (!uri) {
      this.toast(this.label('本机没有该附件原件', 'The original attachment is unavailable on this device.'));
      return;
    }
    try {
      if (canIUse('SystemCapability.FileManagement.FilePreview.Core') && await filePreview.canPreview(context, uri)) {
        await filePreview.openPreview(context, { uri, title: item.name, mimeType: item.mimeType });
        return;
      }
    } catch {
      // Some devices defer document viewing to a dedicated installed app.
    }
    try {
      await context.startAbility({
        action: 'ohos.want.action.viewData', uri, type: item.mimeType,
        flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION,
        parameters: { 'ohos.ability.params.showDefaultPicker': true },
      });
    } catch {
      this.toast(this.label('无法打开此附件', 'Unable to open this attachment.'));
    }
  }

  private attachmentAvifPath(item: NativeAttachment, preview: string): string {
    if (item.mimeType !== 'image/avif' && !preview.endsWith(NATIVE_AVIF_PREVIEW_SUFFIX)) return '';
    const context = this.host();
    const session = this.session();
    try {
      if (session && (!item.local || item.archiveId)) {
        return importedAttachmentOriginalPath(context, session, item) || this.attachments.originalPath(context, item);
      }
      return this.attachments.originalPath(context, item);
    } catch {
      return '';
    }
  }

  private showAttachmentPreview(item: NativeAttachment, uri: string): void {
    this.resetImagePreviewTransform();
    this.imagePreview = { uri: uri, originalPath: this.attachmentAvifPath(item, uri) };
  }

  private messageImageSize(message: NativeConversationMessage): number {
    return message.files?.some((item: NativeAttachment): boolean => !item.isImage) ? 64 : 120;
  }

  @Builder
  private attachmentMenu() {
    Menu() {
      MenuItem(this.sidebarMenuSymbolLabel($r('sys.symbol.camera'), this.label('拍照', 'Take photo')))
        .onClick(() => {
          triggerNativeHaptic('light');
          this.openInlineCamera();
        })
      MenuItem(this.sidebarMenuLabel($r('app.media.native_file'), this.label('本地文件与图片', 'Local files & photos')))
        .onClick(() => {
          this.closeInlineCamera(true);
          void this.acceptDraftFiles();
        })
      createCollaborationServiceMenuItems([CollaborationServiceFilter.ALL], 9)
    }
  }

  @Builder
  private addAttachmentButton() {
    Button({ type: ButtonType.Circle }) {
      Image($r('app.media.native_add')).width(28).height(28)
        .colorFilter(nativeIconTint($r('app.color.native_chat_primary'))).draggable(false)
    }
    .width(30).height(30).padding(0).backgroundColor(Color.Transparent)
    .clickEffect(NATIVE_ICON_CLICK_EFFECT)
    .enabled(this.attachmentIntakeDraftId === null && !this.backupBusy)
    .accessibilityText(this.label('上传附件', "Upload attachment"))
    .bindMenu(this.attachmentMenu(), {
      placement: Placement.TopRight,
      borderRadius: 16,
      targetSpace: LengthMetrics.vp(6),
    })
  }

  @Builder
  private attachmentThumbnail(item: NativeAttachment, size: number, preview: string, openable: boolean = true) {
    Stack() {
      NativeAvifImage({ uri: preview, originalPath: this.attachmentAvifPath(item, preview),
        fit: ImageFit.Cover, active: this.visible && !this.imagePreview,
        thumbPx: Math.max(128, Math.round(size * (isHarmonyLowPerfDevice() ? 2.0 : 2.5))) })
    }
      .width(size).height(size).borderRadius(12).clip(true).accessibilityText(item.name)
      .accessibilityLevel(openable ? 'auto' : 'no-hide-descendants')
      .hitTestBehavior(openable ? HitTestMode.Default : HitTestMode.None)
      .onClick(() => { if (openable) void this.openAttachment(item); })
  }

  @Builder
  private messageAttachmentTile(prompt: NativeConversationMessage, item: NativeAttachment, preview: string) {
    if (preview) {
      this.messageImageTile(prompt, item, preview)
    } else {
      NativeDocumentCard({
        name: item.name, bytes: item.size, fontScale: this.appFontScale(), locale: this.settings.locale,
        status: this.reply()?.uploadingIds.includes(item.id) ? 'uploading' :
          this.messageUploadFailure(prompt, item) ? 'failed' : 'ready',
        detail: this.messageUploadFailure(prompt, item)?.detail ?? '',
        retryable: this.canRetryMessageUpload(prompt, item), openable: this.hasAttachmentOriginal(item),
        onAction: () => {
          if (this.messageUploadFailure(prompt, item)) this.retryMessageUpload(prompt, item);
          else void this.openAttachment(item);
        },
      })
    }
  }

  private hasAttachmentOriginal(item: NativeAttachment): boolean {
    if (item.local) return true;
    const session = this.session();
    return !!session && !!importedAttachmentOriginalUri(this.host(), session, item);
  }

  @Builder
  private messageImageTile(prompt: NativeConversationMessage, item: NativeAttachment, preview: string) {
    Stack() {
      this.attachmentThumbnail(item, this.messageImageSize(prompt), preview)
      if (this.reply()?.uploadingIds.includes(item.id)) {
        Row() { LoadingProgress().width(20).height(20).color(Color.White) }
        .width('100%').height('100%').justifyContent(FlexAlign.Center)
        .backgroundColor('#55000000').borderRadius(12).accessibilityText(this.label('正在上传', "Uploading"))
      } else if (this.messageUploadFailure(prompt, item)) {
        if (this.canRetryMessageUpload(prompt, item)) {
          Button({ type: ButtonType.Normal }) {
            Column({ space: 2 }) {
              Image($r('app.media.native_retry')).width(18).height(18).colorFilter(nativeIconTint(Color.White))
              Text(this.label('重试上传', "Retry upload")).fontSize(this.appFontSize(11)).fontColor(Color.White).maxLines(1)
            }
          }
          .width('100%').height('100%').padding(0).backgroundColor('#88000000')
          .border({ width: 1, color: $r('app.color.native_chat_error') }).borderRadius(12)
          .accessibilityText(this.label('重试上传', "Retry upload") + ': ' + item.name)
          .accessibilityDescription(this.messageUploadFailure(prompt, item)?.detail ?? '')
          .onClick(() => { this.retryMessageUpload(prompt, item); })
        } else {
          Text(this.messageUploadFailure(prompt, item)?.detail || this.label('上传失败', "Upload failed"))
            .width('100%').height('100%').textAlign(TextAlign.Center).fontSize(this.appFontSize(11)).maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).fontColor(Color.White).padding(6)
            .backgroundColor('#88000000').borderRadius(12)
        }
      }
    }
    .width(this.messageImageSize(prompt)).height(this.messageImageSize(prompt))
  }

  @Builder
  private draftImageFailureReason(error: string) {
    if (error && error !== this.label('上传失败', 'Upload failed')) {
      Text(error).fontSize(this.appFontSize(11)).lineHeight(this.appFontSize(14)).fontWeight(FontWeight.Medium)
        .fontColor(Color.White).textAlign(TextAlign.Center).maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis }).accessibilityLevel('no')
    }
  }

  @Builder
  private draftImageCard(file: NativeDraftAttachment, preview: string) {
    Stack() {
      this.attachmentThumbnail(file.item, DRAFT_IMAGE_SIZE, preview, file.state === 'ready')
      if (file.state === 'uploading') {
        Row() { LoadingProgress().width(20).height(20).color(Color.White) }
        .width('100%').height('100%').justifyContent(FlexAlign.Center)
        .backgroundColor('#4D000000').accessibilityText(this.label('正在上传', 'Uploading'))
      } else if (file.state === 'failed' && file.retryable) {
        Button({ type: ButtonType.Normal, buttonStyle: ButtonStyleMode.TEXTUAL }) {
          Column({ space: 2 }) {
            Image($r('app.media.native_retry')).width(18).height(18).colorFilter(nativeIconTint(Color.White))
              .accessibilityLevel('no')
            this.draftImageFailureReason(file.error)
          }
        }
        .width('100%').height('100%').padding({ left: 3, right: 3 }).backgroundColor('#7A000000')
        .accessibilityText(this.label('重试上传', 'Retry upload'))
        .accessibilityDescription(file.error)
        .onClick(() => { void this.uploadDraftFile(this.history.activeId ?? '', file.item); })
      } else if (file.state === 'failed') {
        Column() {
          this.draftImageFailureReason(file.error)
        }
        .width('100%').height('100%').padding({ left: 3, right: 3, bottom: 7 })
        .justifyContent(FlexAlign.End).backgroundColor('#3D000000').accessibilityText(file.error)
      }
    }
    .width(DRAFT_IMAGE_SIZE).height(DRAFT_IMAGE_SIZE)
    .border({ width: 1, color: file.state === 'failed' ? $r('app.color.native_chat_error') :
      $r('app.color.native_attachment_border') }).borderRadius(16).clip(true)
  }

  @Builder
  private draftAttachmentStrip() {
    if (this.draftFiles.length) {
      Scroll() {
        Row({ space: 10 }) {
          ForEach(this.draftFiles, (file: NativeDraftAttachment) => {
            Stack({ alignContent: Alignment.TopEnd }) {
              if (this.attachmentPreview(file.item)) {
                this.draftImageCard(file, this.attachmentPreview(file.item))
              } else {
                NativeDocumentCard({
                  name: file.item.name, bytes: file.item.size, status: file.state, detail: file.error,
                  locale: this.settings.locale, fontScale: this.appFontScale(),
                  editable: true, retryable: file.retryable ?? false,
                  openable: file.item.local && file.item.mimeType === 'image/avif',
                  onAction: () => {
                    if (file.state === 'ready') void this.openAttachment(file.item);
                    else void this.uploadDraftFile(this.history.activeId ?? '', file.item);
                  },
                })
              }
              Row() {
                this.iconButton($r('app.media.native_close'), this.label('移除附件', "Remove attachment"), () => { this.removeDraftFile(file.item); },
                  18, 12, Color.White,
                  file.state === 'failed' && !file.retryable ? $r('app.color.native_chat_error') : '#990F1115')
              }
              .margin({ top: 4, right: 4 })
            }
            .width(this.attachmentPreview(file.item) ? DRAFT_IMAGE_SIZE : NATIVE_DOCUMENT_CARD_WIDTH)
            .height(this.attachmentPreview(file.item) ? DRAFT_IMAGE_SIZE : NATIVE_DOCUMENT_CARD_HEIGHT)
            .transition(nativeActionButtonTransition())
          }, (file: NativeDraftAttachment): string => `${file.item.id}:${file.state}`)
        }
        .padding({ left: 12, right: 12 })
      }
      .scrollable(ScrollDirection.Horizontal).width('100%').height(64).scrollBar(BarState.Off).align(Alignment.Start)
      .margin({ top: 12 })
      .transition(nativeFloatingBarTransition())
    }
  }

  @Builder
  private composerField(inline: boolean) {
    Stack({ alignContent: Alignment.Center }) {
      TextArea({ text: this.draft, placeholder: this.label('发消息或按住说话', 'Message or hold to talk'),
        controller: this.composerEditor })
        .width('100%').constraintSize({ minHeight: this.composerFieldMinHeight(inline),
          maxHeight: this.composerFieldMaxHeight(inline) })
        .padding({ top: inline ? 5 : 14, bottom: inline ? 5 : 0, left: inline ? 4 : 16, right: inline ? 4 : 16 })
        .borderRadius(0).fontSize(this.appFontSize(inline ? 14 : 16))
        .lineHeight(this.appFontSize(inline ? 20 : 24))
        .placeholderColor($r('app.color.native_chat_caption'))
        .fontColor($r('app.color.native_chat_primary')).caretColor($r('app.color.native_chat_blue_text'))
        .backgroundColor(Color.Transparent).enterKeyType(EnterKeyType.NEW_LINE)
        .enabled(this.loaded && this.canModifyHistory())
        .onTouch((event: TouchEvent) => { this.handleComposerFieldHoldTouch(event, inline); })
        .id('nuwa-composer').defaultFocus(this.wide())
        .allowDrop(NATIVE_COMPOSER_DROP_TYPES)
        .onDragEnter((event: DragEvent) => { this.trackAttachmentDrag(event); })
        .onDragMove((event: DragEvent) => { this.trackAttachmentDrag(event); })
        .onDragLeave(() => { this.fileDropHint = null; })
        .onDrop((event: DragEvent) => { this.dropAttachments(event); })
        .editMenuOptions({
          onCreateMenu: (items: TextMenuItem[]): TextMenuItem[] => {
            if (this.authenticated() && this.canReceiveFileDrop() &&
              !items.some((item: TextMenuItem): boolean => item.id.equals(TextMenuItemId.PASTE)) &&
              hasNativeClipboardAttachments()) {
              items.unshift({ content: this.label('粘贴', 'Paste'), id: TextMenuItemId.PASTE });
            }
            return items;
          },
          onMenuItemClick: (item: TextMenuItem, selection: TextRange): boolean =>
            item.id.equals(TextMenuItemId.PASTE) && this.pasteComposerAttachments(selection),
        })
        .onKeyPreIme((event: KeyEvent): boolean => {
          if (event.type !== KeyType.Down || event.keyCode !== KeyCode.KEYCODE_V ||
            !event.getModifierKeyState?.(['Ctrl']) || event.getModifierKeyState?.(['Alt']) ||
            event.getModifierKeyState?.(['Shift'])) return false;
          return this.pasteComposerAttachments(this.composerSelection);
        })
        .onFocus(() => {
          if (this.inlineCameraOpen) {
            if (this.pendingInlinePhoto !== null) {
              this.commitInlineCapturedPhoto(this.pendingInlinePhoto, false);
            } else {
              this.closeInlineCamera(true);
            }
          }
          this.getUIContext().animateTo({ curve: nativeSpringCurve(0.28, 0.82) }, () => {
            this.composerFocused = true;
            this.compactToolsOpen = false;
          });
        })
        .onBlur(() => {
          this.getUIContext().animateTo({ curve: nativeSpringCurve(0.28, 0.86) }, () => {
            this.composerFocused = false;
          });
        })
        .onTextSelectionChange((start: number, end: number) => {
          if (this.composerFocused) this.composerSelection = { start, end };
        })
        .onChange((value: string) => {
          this.updateDraftText(value);
          this.syncContinuationState();
        })
    }
    .width(inline ? undefined : '100%').layoutWeight(inline ? 1 : 0)
  }

  @Builder
  private composerToggles() {
    this.togglePill('thinking', $r('app.media.native_think'), () => this.label('深度思考', 'DeepThink'), () => this.settings.thinking, () => {
      this.settings.thinking = !this.settings.thinking;
      void this.saveSettings();
      this.syncContinuationState();
    })
    this.togglePill('search', $r('app.media.native_web_search'), () => this.label('智能搜索', 'Search'), () => this.settings.search, () => {
      this.settings.search = !this.settings.search;
      void this.saveSettings();
      this.syncContinuationState();
    })
  }

  @Builder
  private composerAction() {
    if (this.reply()) {
      Row() {
        this.iconButton($r('app.media.native_stop'), this.label('停止生成', 'Stop generating'),
          () => {
            triggerNativeHaptic('medium');
            this.stopReadAloud();
            this.stopReply();
          }, this.compact() ? 26 : 30, 14,
          Color.White, $r('app.color.native_chat_blue'))
      }
      .transition(nativeActionButtonTransition())
    } else if (this.canTriggerComposerSend()) {
      this.composerSendButton()
    } else {
      this.voiceButton()
    }
  }

  @Builder
  private composerSendButton() {
    Row() {
      this.iconButton($r('app.media.native_send'), this.label('发送', 'Send'), () => {
        triggerNativeHaptic('light');
        if (this.pendingInlinePhoto !== null) {
          this.commitInlineCapturedPhoto(this.pendingInlinePhoto, true);
          return;
        }
        this.closeInlineCamera(true);
        this.getUIContext().animateTo({ curve: nativeSpringCurve(0.28, 0.82) }, () => {
          this.sendDraft();
        });
      },
        this.compact() ? 26 : 30, 15, Color.White, $r('app.color.native_chat_blue'), () => this.loaded && this.canTriggerComposerSend())
    }
    .transition(nativeActionButtonTransition())
  }

  @Builder
  private compactComposer() {
    if (this.compactToolsOpen) {
      Row({ space: 6 }) {
        this.composerToggles()
        this.iconButton($r('app.media.native_add'), this.label('上传附件', 'Upload attachment'), () => {
          this.compactToolsOpen = false;
          void this.acceptDraftFiles();
        }, 28, 22, $r('app.color.native_chat_primary'), Color.Transparent,
        () => this.attachmentIntakeDraftId === null && !this.backupBusy)
      }
      .width('100%').padding({ left: 8, right: 8, top: 5, bottom: 4 })
      .border({ width: { bottom: 1 }, color: $r('app.color.native_chat_stroke') })
      .transition(nativeFloatingBarTransition())
    }
    Row() {
      Stack({ alignContent: Alignment.TopEnd }) {
        Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.TEXTUAL }) {
          Image($r('app.media.native_add')).width(22).height(22)
            .colorFilter(nativeIconTint($r('app.color.native_chat_primary')))
            .rotate({ angle: this.compactToolsOpen ? 45 : 0 })
            .animation({ curve: nativeSpringCurve(0.28, 0.84) })
        }
        .width(28).height(28).padding(0).accessibilityText(this.label('对话工具', 'Chat tools'))
        .accessibilitySelected(this.compactToolsOpen)
        .onClick(() => {
          triggerNativeHaptic('selection');
          this.getUIContext().animateTo({ curve: nativeSpringCurve(0.28, 0.86) }, () => {
            this.compactToolsOpen = !this.compactToolsOpen;
          });
        })
        if (!this.compactToolsOpen && (this.settings.search || this.settings.thinking)) {
          Circle().width(6).height(6).fill($r('app.color.native_chat_blue')).margin({ top: 3, right: 3 })
            .hitTestBehavior(HitTestMode.None)
        }
      }
      .width(28).height(28).margin({ right: 4 })
      this.composerField(true)
      this.composerAction()
    }
    .width('100%').alignItems(VerticalAlign.Bottom).padding({ left: 5, right: 5, top: 3, bottom: 3 })
  }

  @Builder
  private holdToTalkComposerBar() {
    Column() {
      Row() {
        Text(this.label('按住说话', 'Hold to Talk'))
          .fontSize(this.appFontSize(16))
          .fontWeight(FontWeight.Medium)
          .fontColor(this.reply() ? $r('app.color.native_chat_caption') : $r('app.color.native_chat_primary'))
      }
      .width('100%')
      .height(48)
      .justifyContent(FlexAlign.Center)
      .backgroundColor(this.holdBarPressing ? $r('app.color.native_chat_surface') : Color.Transparent)
      .onTouch((event: TouchEvent) => { this.handleHoldBarTouch(event); })

      Row()
        .width('100%')
        .height(0.6)
        .backgroundColor($r('app.color.native_chat_stroke'))
    }
    .width('100%')
  }

  private showComposerVoiceSlot(): boolean {
    return !!this.reply() || this.holdBarMode || !this.hasComposerText();
  }

  private showComposerSendSlot(): boolean {
    return !!this.reply() ||
      (this.holdBarMode ? this.hasComposerAttachmentOrPending() : this.canTriggerComposerSend());
  }

  @Builder
  private morphingComposerActionCluster() {
    Row({ space: 10 }) {
      this.addAttachmentButton()
      // Unified Morphing Action Slot (30vp when single, springs smoothly to 70vp when both Voice & Send/Stop are shown).
      // Typing "" <-> "text" keeps width locked at 30vp so [⊕] NEVER jumps while Voice & Send morph in-place!
      Stack() {
        Row() {
          this.voiceButton()
        }
        .width(30)
        .height(30)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .position({ left: 0, top: 0 })
        .zIndex(this.showComposerVoiceSlot() ? 2 : 1)
        .scale(this.showComposerVoiceSlot() ? { x: 1.0, y: 1.0 } : { x: 0.56, y: 0.56 })
        .opacity(this.showComposerVoiceSlot() ? 1.0 : 0.0)
        .hitTestBehavior(this.showComposerVoiceSlot() ? HitTestMode.Default : HitTestMode.None)
        .animation({ curve: nativeSpringCurve(0.24, 0.78) })

        Row() {
          if (this.reply()) {
            this.iconButton($r('app.media.native_stop'), this.label('停止生成', 'Stop generating'),
              () => {
                triggerNativeHaptic('medium');
                this.stopReadAloud();
                this.stopReply();
              }, 30, 14, Color.White, $r('app.color.native_chat_blue'))
          } else {
            this.iconButton($r('app.media.native_send'), this.label('发送', 'Send'), () => {
              triggerNativeHaptic('light');
              if (this.pendingInlinePhoto !== null) {
                this.commitInlineCapturedPhoto(this.pendingInlinePhoto, true);
                return;
              }
              this.closeInlineCamera(true);
              this.getUIContext().animateTo({ curve: nativeSpringCurve(0.28, 0.82) }, () => {
                this.sendDraft();
              });
            }, 30, 15, Color.White, $r('app.color.native_chat_blue'),
            () => this.loaded && this.canTriggerComposerSend())
          }
        }
        .width(30)
        .height(30)
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
        .position({ right: 0, top: 0 })
        .zIndex(this.showComposerSendSlot() ? 2 : 1)
        .scale(this.showComposerSendSlot() ? { x: 1.0, y: 1.0 } : { x: 0.56, y: 0.56 })
        .translate({ y: this.showComposerSendSlot() ? 0 : 3 })
        .opacity(this.showComposerSendSlot() ? 1.0 : 0.0)
        .hitTestBehavior(this.showComposerSendSlot() ? HitTestMode.Default : HitTestMode.None)
        .animation({ curve: nativeSpringCurve(0.24, 0.78) })
      }
      .width(this.showComposerVoiceSlot() && this.showComposerSendSlot() ? 70 : 30)
      .height(30)
      .animation({ curve: nativeSpringCurve(0.26, 0.84) })
    }
  }

  @Builder
  private composer() {
    Column({ space: this.compact() ? 0 : 2 }) {
      this.draftAttachmentStrip()
      if (this.compact()) {
        this.compactComposer()
      } else {
        if (this.holdBarMode) {
          this.holdToTalkComposerBar()
        } else {
          this.composerField(false)
        }
        Row({ space: 8 }) {
          Row({ space: 8 }) {
            this.composerToggles()
          }
          .layoutWeight(1).clip(true)
          .onAreaChange((_before: Area, after: Area) => { this.composerToggleWidth = Number(after.width); })
          this.morphingComposerActionCluster()
        }
        .width('100%').padding({ left: 12, right: 12, top: this.holdBarMode ? 10 : 8, bottom: 12 })
      }
    }
    .width('100%').borderRadius(this.compact() ? 18 : 24)
    .attributeModifier(this.composerElevatedModifier)
    .border({
      width: this.composerFocused ? 1.15 : 0.85,
      color: this.composerFocused ? $r('app.color.native_glass_focus_rim') : $r('app.color.native_glass_rim'),
    })
    .shadow(this.composerFocused
      ? { radius: 24, offsetY: 6, color: '#263964FE' }
      : { radius: 20, offsetY: 6, color: $r('app.color.native_glass_composer_shadow') })
    .scale(this.composerFocused ? { x: 1.008, y: 1.008 } : { x: 1.0, y: 1.0 })
    .translate({ y: this.composerFocused ? -2 : 0 })
    .animation({ curve: nativeSpringCurve(0.28, 0.84) })
  }

  @Builder
  private branchControls(message: NativeConversationMessage) {
    if (this.versions(message).length > 1) {
      Row({ space: 2 }) {
        this.iconButton($r('app.media.native_chevron_left'), this.label('上一个版本', "Previous version"), () => { this.changeVersion(message, -1); },
          28, 14, $r('app.color.native_chat_action'), Color.Transparent,
          () => this.canChangeVersion() && this.version(message) > 0)
        Text(`${this.version(message) + 1} / ${this.versions(message).length}`)
          .fontSize(this.appFontSize(15)).lineHeight(18).fontWeight(FontWeight.Medium)
          .fontFeature('"tnum" 1').fontColor($r('app.color.native_chat_action'))
        this.iconButton($r('app.media.native_chevron_right'), this.label('下一个版本', "Next version"), () => { this.changeVersion(message, 1); },
          28, 14, $r('app.color.native_chat_action'), Color.Transparent,
          () => this.canChangeVersion() && this.version(message) + 1 < this.versions(message).length)
      }
      .id(nativeBranchControlsId(message.id))
    }
  }

  private showMessageActions(message: NativeConversationMessage, index: number): boolean {
    const latest = message.role === 'user' ? this.visibleMessageCount - 2 : this.visibleMessageCount - 1;
    return index >= latest || this.messageActionsId === message.id || this.hoveredMessageId === message.id ||
      this.readingId === message.id;
  }

  private hoverMessage(id: string, hovered: boolean): void {
    if (hovered) this.hoveredMessageId = id;
    else if (this.hoveredMessageId === id) this.hoveredMessageId = '';
  }

  private userBubbleWidth(content: string): number {
    // Fast-path: any prompt over 140 chars is guaranteed to fill the bubble's maxWidth constraint,
    // avoiding costly synchronous text layout measurement on huge 30KB+ pasted passages.
    if (content.length > 140) {
      return 9999;
    }
    const ui = this.getUIContext();
    const textWidth = ui.getMeasureUtils().measureText({ textContent: content, fontSize: this.appFontSize(16) });
    return ui.px2vp(textWidth) + 2 * USER_BUBBLE_HORIZONTAL_PADDING;
  }

  private visibleMessageAttachments(message: NativeConversationMessage): NativeAttachment[] {
    const files = message.files;
    if (!files || files.length <= 12 || this.expandedImageMessageIds.includes(message.id)) {
      return files ?? [];
    }
    // Cap initial mounted attachment tiles per message at 12 so pasting 40–80 photos in a single turn
    // never blasts the hardware JPEG decoder with dozens of concurrent decodes on one frame.
    return files.slice(0, 12);
  }

  private hiddenMessageAttachmentCount(message: NativeConversationMessage): number {
    const files = message.files;
    if (!files || files.length <= 12 || this.expandedImageMessageIds.includes(message.id)) {
      return 0;
    }
    return files.length - 12;
  }

  @Builder
  private userMessage(message: NativeConversationMessage, index: number) {
    Column({ space: 6 }) {
      if (message.files?.length) {
        Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.End,
          space: { main: LengthMetrics.vp(10), cross: LengthMetrics.vp(10) } }) {
          ForEach(this.visibleMessageAttachments(message), (file: NativeAttachment) => {
            this.messageAttachmentTile(message, file, this.attachmentPreview(file))
          }, (file: NativeAttachment): string => file.id)
          if (this.hiddenMessageAttachmentCount(message) > 0) {
            Button({ type: ButtonType.Normal }) {
              Column({ space: 2 }) {
                Text(`+${this.hiddenMessageAttachmentCount(message)}`)
                  .fontSize(this.appFontSize(17)).fontWeight(FontWeight.Bold)
                  .fontColor($r('app.color.native_chat_primary'))
                Text(this.label('展开全部', 'Show all'))
                  .fontSize(this.appFontSize(11)).fontColor($r('app.color.native_chat_secondary'))
              }
              .justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
            }
            .width(this.messageImageSize(message)).height(this.messageImageSize(message))
            .borderRadius(12).backgroundColor($r('app.color.native_chat_field'))
            .border({ width: 1, color: $r('app.color.native_chat_stroke') })
            .clickEffect(NATIVE_PILL_CLICK_EFFECT)
            .onClick(() => {
              if (!this.expandedImageMessageIds.includes(message.id)) {
                this.expandedImageMessageIds = [...this.expandedImageMessageIds, message.id];
              }
            })
          }
        }
        .width('100%')
      }
      if (message.id === this.editId) {
        Column() {
          TextArea({ text: this.editText, controller: this.messageEditor })
            .id('nuwa-message-editor').width('100%').constraintSize({ minHeight: 44, maxHeight: 202 })
            .padding({ left: 16, right: 16, top: 10, bottom: 10 }).borderRadius(0)
            .fontSize(this.appFontSize(16)).lineHeight(this.appFontSize(24))
            .fontColor($r('app.color.native_chat_primary')).caretColor($r('app.color.native_chat_blue_text'))
            .backgroundColor(Color.Transparent).enterKeyType(EnterKeyType.NEW_LINE)
            .accessibilityText(this.label('编辑消息', 'Edit message')).enabled(!this.reply() && this.canModifyHistory())
            .onChange((value: string, preview?: PreviewText) => {
              this.editorComposing = !!preview?.value;
              this.editText = value;
            })
            .onKeyEvent((event: KeyEvent): boolean => this.editMessageKey(event, message))
            .onFocus(() => { this.editorFocused = true; })
            .onBlur(() => { this.editorFocused = false; })
            .onAreaChange((_old: Area, area: Area) => {
              if (Number(area.height) > 0) this.focusMessageEditor(message.id);
            })
          Row({ space: 8 }) {
            Button(this.label('取消', 'Cancel'), { type: ButtonType.Capsule })
              .height(32).constraintSize({ minWidth: 58 }).padding({ left: 14, right: 14 })
              .fontSize(this.appFontSize(14)).fontWeight(FontWeight.Normal).fontColor($r('app.color.native_chat_primary'))
              .border({ width: 1, color: $r('app.color.native_chat_editor_button_border') }).backgroundColor(Color.Transparent)
              .onClick(() => { this.closeMessageEditor(); })
            Button(this.label('发送', 'Send'), { type: ButtonType.Capsule })
              .height(32).constraintSize({ minWidth: 58 }).padding({ left: 14, right: 14 })
              .fontSize(this.appFontSize(14)).fontWeight(FontWeight.Medium).fontColor(Color.White)
              .backgroundColor($r('app.color.native_chat_blue'))
              .enabled(this.canSendMessageEdit(message)).onClick(() => { this.edit(message); })
          }
          .width('100%').justifyContent(FlexAlign.End).padding({ top: 6, bottom: 10, left: 10, right: 10 })
        }
        .width('100%').borderRadius(22).border({ width: 1, color: $r('app.color.native_chat_blue') })
        .clip(true).backgroundColor($r('app.color.native_chat_bg'))
      } else {
        if (message.content) {
          Text(message.content).fontSize(this.appFontSize(16)).lineHeight(this.appFontSize(24)).fontColor($r('app.color.native_chat_primary'))
            .width(this.userBubbleWidth(message.content))
            .constraintSize({ maxWidth: this.viewportWidth < 440 ? 'calc(100% - 68vp)' : 'calc(100% - 88vp)' })
            .padding({ left: USER_BUBBLE_HORIZONTAL_PADDING, right: USER_BUBBLE_HORIZONTAL_PADDING, top: 10, bottom: 10 })
            .borderRadius(22)
            .backgroundColor($r('app.color.native_chat_bubble')).copyOption(CopyOptions.LocalDevice)
        }
        Row({ space: 10 }) {
          Row({ space: 10 }) {
            if (message.content) {
              NativeMessageCopyButton({ text: message.content, locale: this.settings.locale })
            }
            this.iconButton($r('app.media.native_edit'), this.label('编辑消息', 'Edit message'), () => { this.openMessageEditor(message); },
              28, 16, $r('app.color.native_chat_action'), Color.Transparent, () => !this.reply() && this.canModifyHistory())
          }
          .opacity(this.showMessageActions(message, index) ? 1 : 0)
          .onFocus(() => { this.messageActionsId = message.id; })
          this.branchControls(message)
        }
      }
    }
    .width('100%').alignItems(HorizontalAlign.End).padding({ top: index === 0 ? 34 : 0, bottom: 16 })
    .onHover((hovered: boolean) => { this.hoverMessage(message.id, hovered); })
    .parallelGesture(TapGesture().onAction(() => { this.messageActionsId = message.id; }))
  }

  private closeSources(): void {
    if (this.sourcePanelEntry) {
      this.sourcePanelEntry = '';
      this.panelSources = [];
    }
  }

  private toggleSources(entry: string, sources: NativeChatSource[]): void {
    if (this.sourcePanelEntry === entry) {
      this.closeSources();
    } else if (sources.length > 0) {
      this.panelSources = sources;
      this.sourcePanelEntry = entry;
    }
  }

  private openCitation(sources: NativeChatSource[], index: number): void {
    const source = sources.find((item: NativeChatSource): boolean => item.index === index);
    if (source) this.openChatLink(source.url);
  }

  private openChatLink(value: string): void {
    const target = safeNativeSourceUrl(value);
    if (!target || this.chatLinkUrl) return;
    this.getUIContext().getFocusController().clearFocus();
    this.chatLinkController = new webview.WebviewController();
    this.chatLinkUrl = target;
  }

  private backFromChatLink(): void {
    try {
      if (this.chatLinkController.accessBackward()) {
        this.chatLinkController.backward();
        return;
      }
    } catch {
      // The browser is still attaching or is no longer available.
    }
    this.chatLinkUrl = '';
  }

  @Builder
  private sourcesSummary(entry: string, sources: NativeChatSource[]) {
    if (sources.length) {
      Button({ type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL }) {
        Row({ space: 6 }) {
          NativeSourceThumbnails({
            sources: sources, borderTint: this.sourcePanelEntry === entry ? $r('app.color.native_chat_field') :
              $r('app.color.native_chat_bg'),
          })
          Text(this.label(`${sources.length} 个网页`, sources.length === 1 ? '1 web page' : `${sources.length} web pages`))
            .fontSize(this.appFontSize(13)).fontColor($r('app.color.native_chat_primary'))
        }
      }
      .height(32).padding({ left: 5, right: 10 }).margin({ top: 16 })
      .border({ width: 1, color: $r('app.color.native_chat_stroke') })
      .backgroundColor(this.sourcePanelEntry === entry ? $r('app.color.native_chat_field') :
        $r('app.color.native_chat_bg'))
      .onClick(() => { this.toggleSources(entry, sources); })
    }
  }

  private withCitationMarkers(text: string, citations: NativeChatCitation[], start: number = 0): string {
    const ordered = citations.filter((citation: NativeChatCitation): boolean => citation.offset >= start)
      .sort((left: NativeChatCitation, right: NativeChatCitation): number => left.offset - right.offset);
    let result = '';
    let cursor = start;
    for (const citation of ordered) {
      const offset = Math.max(cursor, Math.min(text.length, citation.offset));
      result += `${text.slice(cursor, offset)}[citation:${citation.sourceIndex}]`;
      cursor = offset;
    }
    return result + text.slice(cursor);
  }

  @Builder
  private replyContent(message: () => NativeConversationMessage, thinking: () => boolean) {
    if (message().toolTimeline || (thinking() && !!message().thinking && !message().reasoning)) {
      NativeToolTimelinePanel({
        view: message().toolTimeline ?? EMPTY_TIMELINE, sources: message().sources ?? [],
        citations: message().citations ?? [], fontScale: this.appFontScale(), locale: this.settings.locale,
        theme: this.settings.theme,
        alwaysExpandThinking: this.settings.alwaysExpandThinking,
        streaming: message().status === 'pending' || message().status === 'streaming',
        thinking: message().thinking || undefined, stopped: message().status === 'stopped',
        hasResponse: !!this.assistantResponseText(message()),
        messageId: message().id, activeSourceEntry: this.sourcePanelEntry, citationHoverEnabled: this.wide(),
        onSources: (entry: string, sources: NativeChatSource[]): void => { this.toggleSources(entry, sources); },
        onOpenLink: (target: string): void => { this.openChatLink(target); },
      })
    } else if (message().reasoning) {
      NativeStandaloneThinkingPanel({
        reasoning: message().reasoning,
        thinking: thinking(),
        hasResponse: !!this.assistantResponseText(message()),
        stopped: message().status === 'stopped',
        locale: this.settings.locale,
        fontScale: this.appFontScale(),
        theme: this.settings.theme,
        alwaysExpandThinking: this.settings.alwaysExpandThinking,
      })
    }
    if (message().content.length > (message().toolTimeline?.answerOffset ?? 0)) {
      NativeMarkdown({
        content: this.withCitationMarkers(message().content, message().citations ?? [], message().toolTimeline?.answerOffset ?? 0),
        fontScale: this.appFontScale(), viewportWidth: this.viewportWidth, hasCitations: true,
        citationSources: message().sources ?? [], citationHoverEnabled: this.wide(),
        locale: this.settings.locale, theme: this.settings.theme,
        loading: message().status === 'pending' || message().status === 'streaming',
        onCitation: (index: number): void => { this.openCitation(message().sources ?? [], index); },
        onOpenLink: (target: string): void => { this.openChatLink(target); },
        onStreamTick: (): void => {
          if (this.followLatest && this.laterCount === 0) this.scrollToLatest();
        },
      })
    }
  }

  private replyNotice(message: NativeConversationMessage): NativeReplyNotice {
    if (message.failure) {
      return describeNativeReplyFailure(message.failure, this.settings.locale);
    }
    return { text: this.archivedReplyTemplate(message) || '' };
  }

  private copyableReply(message: NativeConversationMessage): string {
    if (message.stopReason === 'refusal') {
      return this.archivedReplyTemplate(message) || nativeRefusalText(this.settings.locale);
    }
    return this.assistantResponseText(message) || (message.status === 'error' ? this.replyNotice(message).text : '');
  }

  private assistantResponseText(message: NativeConversationMessage): string {
    if (message.stopReason === 'refusal') return '';
    const answer = message.content.slice(message.toolTimeline?.answerOffset ?? 0);
    if (message.status === 'error' || message.status === 'pending' || message.status === 'streaming') return answer;
    const template = this.archivedReplyTemplate(message);
    return answer && template ? answer + '\n\n' + template : answer || template;
  }

  @Builder
  private replyErrorNotice(message: NativeConversationMessage) {
    Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
      Text(this.replyNotice(message).text).fontSize(this.appFontSize(14)).fontColor($r('app.color.native_chat_error'))
      if (this.replyNotice(message).action === 'api-key') {
        Button(this.label('更换 API Key', 'Change API Key'), { buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(32).fontSize(this.appFontSize(13)).onClick(() => { this.openSettings('account'); })
      } else if (this.replyNotice(message).action === 'top-up') {
        Button(this.label('前往充值', 'Top up'), { buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(32).fontSize(this.appFontSize(13)).onClick(() => { void this.openLink('https://platform.deepseek.com/top_up'); })
      }
    }
    .width('100%')
  }

  private activeReplyMessage(id: string): NativeConversationMessage | undefined {
    const message = this.reply()?.message;
    return message?.id === id ? message : undefined;
  }

  private replyContentReady(id: string): boolean {
    const message = this.activeReplyMessage(id);
    return !message || !!(message.content || message.reasoning || message.thinking || message.toolTimeline?.steps.length);
  }

  @Builder
  private characterImAssistantMessage(char: CharacterCard, liveMsg: NativeConversationMessage, settledMsg: NativeConversationMessage, index: number) {
    Row({ space: 10 }) {
      NativeCharacterAvatar({
        avatarPreset: char.avatarPreset,
        avatarUri: char.avatarUri ?? '',
        characterName: char.name,
        avatarSize: 34,
        onAvatarClick: (): void => {
          this.openCharacterStudio(char.id, false);
        },
      })
      Column({ space: 6 }) {
        if (this.activeReplyMessage(settledMsg.id)) {
          if (liveMsg.content.trim().length > 0) {
            ForEach(
              splitStreamingCharacterBubbles(liveMsg.content.slice(liveMsg.toolTimeline?.answerOffset ?? 0), true).committedBubbles,
              (bubble: string, bIdx: number) => {
                Column() {
                  NativeMarkdown({
                    content: bubble,
                    fontScale: this.appFontScale(),
                    viewportWidth: Math.max(200, this.viewportWidth - 96),
                    hasCitations: true,
                    citationSources: liveMsg.sources ?? [],
                    citationHoverEnabled: this.wide(),
                    locale: this.settings.locale,
                    theme: this.settings.theme,
                    loading: false,
                    onCitation: (citIdx: number): void => { this.openCitation(liveMsg.sources ?? [], citIdx); },
                    onOpenLink: (target: string): void => { this.openChatLink(target); },
                  })
                }
                .padding({ left: 14, right: 14, top: 9, bottom: 9 })
                .borderRadius({ topLeft: bIdx === 0 ? 6 : 18, topRight: 18, bottomLeft: 18, bottomRight: 18 })
                .backgroundColor($r('app.color.native_chat_surface'))
                .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
                .constraintSize({ maxWidth: '88%' })
              },
              (bubble: string, bIdx: number): string => `${settledMsg.id}_cb_${bIdx}_${bubble.length}`,
            )
          }
          if ((splitStreamingCharacterBubbles(liveMsg.content.slice(liveMsg.toolTimeline?.answerOffset ?? 0), true).activeBubble ?? '').length > 0) {
            Column() {
              NativeMarkdown({
                content: splitStreamingCharacterBubbles(liveMsg.content.slice(liveMsg.toolTimeline?.answerOffset ?? 0), true).activeBubble ?? '',
                fontScale: this.appFontScale(),
                viewportWidth: Math.max(200, this.viewportWidth - 96),
                hasCitations: true,
                citationSources: liveMsg.sources ?? [],
                citationHoverEnabled: this.wide(),
                locale: this.settings.locale,
                theme: this.settings.theme,
                loading: true,
                onCitation: (citIdx: number): void => { this.openCitation(liveMsg.sources ?? [], citIdx); },
                onOpenLink: (target: string): void => { this.openChatLink(target); },
                onStreamTick: (): void => {
                  if (this.followLatest && this.laterCount === 0) this.scrollToLatest();
                },
              })
            }
            .padding({ left: 14, right: 14, top: 9, bottom: 9 })
            .borderRadius({ topLeft: 18, topRight: 18, bottomLeft: 18, bottomRight: 18 })
            .backgroundColor($r('app.color.native_chat_surface'))
            .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
            .constraintSize({ maxWidth: '88%' })
          }
          if (splitStreamingCharacterBubbles(liveMsg.content.slice(liveMsg.toolTimeline?.answerOffset ?? 0), true).showTypingIndicator ||
            this.characterLiveSearchStatus(liveMsg).length > 0) {
            NativeCharacterTypingBubble({
              statusText: this.characterLiveSearchStatus(liveMsg),
              fontScale: this.appFontScale(),
            })
          }
        } else if (settledMsg.stopReason === 'refusal') {
          Column() {
            NativeMarkdown({
              content: this.copyableReply(settledMsg),
              fontScale: this.appFontScale(),
              locale: this.settings.locale,
              theme: this.settings.theme,
              onOpenLink: (target: string): void => { this.openChatLink(target); },
            })
          }
          .padding({ left: 14, right: 14, top: 9, bottom: 9 })
          .borderRadius({ topLeft: 6, topRight: 18, bottomLeft: 18, bottomRight: 18 })
          .backgroundColor($r('app.color.native_chat_surface'))
          .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
          .constraintSize({ maxWidth: '88%' })
        } else {
          ForEach(
            splitCharacterChatBubbles(
              this.withCitationMarkers(settledMsg.content, settledMsg.citations ?? [], settledMsg.toolTimeline?.answerOffset ?? 0)
            ),
            (bubble: string, bIdx: number) => {
              Column() {
                NativeMarkdown({
                  content: bubble,
                  fontScale: this.appFontScale(),
                  viewportWidth: Math.max(200, this.viewportWidth - 96),
                  hasCitations: true,
                  citationSources: settledMsg.sources ?? [],
                  citationHoverEnabled: this.wide(),
                  locale: this.settings.locale,
                  theme: this.settings.theme,
                  loading: false,
                  onCitation: (citIdx: number): void => { this.openCitation(settledMsg.sources ?? [], citIdx); },
                  onOpenLink: (target: string): void => { this.openChatLink(target); },
                })
              }
              .padding({ left: 14, right: 14, top: 9, bottom: 9 })
              .borderRadius({ topLeft: bIdx === 0 ? 6 : 18, topRight: 18, bottomLeft: 18, bottomRight: 18 })
              .backgroundColor($r('app.color.native_chat_surface'))
              .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
              .constraintSize({ maxWidth: '88%' })
            },
            (bubble: string, bIdx: number): string => `${settledMsg.id}_sb_${bIdx}_${bubble.length}`,
          )
        }
        if (!this.activeReplyMessage(settledMsg.id)) {
          this.settledReplyControls(settledMsg, index)
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
    .padding({ bottom: 8 })
    .onHover((hovered: boolean) => { this.hoverMessage(settledMsg.id, hovered); })
    .parallelGesture(TapGesture().onAction(() => { this.messageActionsId = settledMsg.id; }))
  }

  @Builder
  private assistantMessage(message: () => NativeConversationMessage, index: number) {
    if (this.activeCharacter()) {
      this.characterImAssistantMessage(
        this.activeCharacter()!,
        this.activeReplyMessage(message().id) ?? message(),
        message(),
        index,
      )
    } else {
      Column({ space: 7 }) {
        if ((this.activeReplyMessage(message().id)?.recalledMemory ?? message().recalledMemory)?.roundNumbers.length) {
          NativeRecalledMemoryPill({
            recalled: this.activeReplyMessage(message().id)?.recalledMemory ?? message().recalledMemory ??
              { roundNumbers: [], spanTitles: [] },
            locale: this.settings.locale,
            fontScale: this.appFontScale(),
            onTap: (): void => { this.openContextSheet(); },
          })
        }
        if (this.invocationsForMessage(message().id).length > 0) {
          NativeCharacterInvocationCards({
            records: this.invocationsForMessage(message().id),
            fontScale: this.appFontScale(),
            locale: this.settings.locale,
          })
        }
        if (!this.replyContentReady(message().id)) {
          Row({ space: 6 }) {
            NativeThinkingSparkles({
              animating: true,
              iconSize: 20,
              dark: this.settings.theme === 'dark',
            })
            NativeActivityShimmerText({
              text: this.label('正在思考', 'Thinking'),
              shimmering: true,
              fontSize: this.appFontSize(15),
            })
          }
          .height(34).padding({ left: 2, right: 2 })
          .accessibilityText(this.label('正在思考', 'Thinking'))
        } else if (!this.activeReplyMessage(message().id) && message().stopReason === 'refusal') {
          NativeMarkdown({ content: this.copyableReply(message()), fontScale: this.appFontScale(),
            locale: this.settings.locale, theme: this.settings.theme,
            onOpenLink: (target: string): void => { this.openChatLink(target); } })
        } else {
          this.replyContent(() => this.activeReplyMessage(message().id) ?? message(), () => {
            const active = this.activeReplyMessage(message().id);
            return !!active && !active.content;
          })
        }
        if (!this.activeReplyMessage(message().id)) {
          this.settledReplyControls(message(), index)
        }
      }
      .width('100%').alignItems(HorizontalAlign.Start).padding({ bottom: 8 })
      .onHover((hovered: boolean) => { this.hoverMessage(message().id, hovered); })
      .parallelGesture(TapGesture().onAction(() => { this.messageActionsId = message().id; }))
    }
  }

  private resetImagePreviewTransform(): void {
    this.imagePreviewZoomed = false;
    this.imagePreviewScale = 1.0;
    this.imagePreviewOffsetX = 0;
    this.imagePreviewOffsetY = 0;
    this.imagePreviewPinchStartScale = 1.0;
    this.imagePreviewPanStartX = 0;
    this.imagePreviewPanStartY = 0;
  }

  private closeImagePreview(): void {
    this.imagePreview = null;
    this.resetImagePreviewTransform();
  }

  private toggleImagePreviewZoom(): void {
    const nextZoomed = this.imagePreviewScale <= 1.05;
    this.getUIContext().animateTo({ duration: 220, curve: Curve.EaseOut }, () => {
      if (nextZoomed) {
        this.imagePreviewScale = 2.2;
        this.imagePreviewOffsetX = 0;
        this.imagePreviewOffsetY = 0;
        this.imagePreviewZoomed = true;
      } else {
        this.resetImagePreviewTransform();
      }
    });
  }

  private replyBillingFor(message: NativeConversationMessage): NativeBillingEstimate | null {
    return estimateNativeReplyBilling(
      message,
      this.settings,
      this.isUsingRankAIFree(),
      !!this.accountToken()
    );
  }

  private openReplyBilling(message: NativeConversationMessage): void {
    const estimate = this.replyBillingFor(message);
    if (!estimate) {
      return;
    }
    this.billingSheetEstimate = estimate;
    this.billingSheetVisible = true;
  }

  @Builder
  private billingSheetPage() {
    if (this.billingSheetEstimate) {
      NativeReplyBillingSheet({
        estimate: this.billingSheetEstimate,
        locale: this.settings.locale,
        fontScale: this.appFontScale(),
        dark: this.isDarkEffective(),
        onClose: (): void => {
          this.billingSheetVisible = false;
          this.billingSheetEstimate = null;
        },
      })
    }
  }

  private billingSheetOptions(): SheetOptions {
    const wide = this.wide();
    const targetHeight = Math.max(340, Math.min(440, Math.round(this.viewportHeight * 0.58)));
    return {
      preferType: wide ? SheetType.CENTER : SheetType.BOTTOM,
      width: wide ? 440 : undefined,
      height: wide ? Math.min(460, Math.max(320, this.viewportHeight - 40)) : targetHeight,
      blurStyle: getEffectiveHarmonyVisualTier() === 'visual' ? BlurStyle.Thick : BlurStyle.NONE,
      backgroundColor: getEffectiveHarmonyVisualTier() === 'visual' && isImmersiveMaterialAvailable()
        ? Color.Transparent
        : $r('app.color.native_chat_sidebar'),
      dragBar: false,
      showClose: false,
    };
  }

  @Builder
  private settledReplyControls(message: NativeConversationMessage, index: number) {
    if (message.stopReason !== 'refusal') {
      if (message.status !== 'error' && this.archivedReplyTemplate(message)) {
        NativeMarkdown({ content: this.archivedReplyTemplate(message), fontScale: this.appFontScale(),
          locale: this.settings.locale, theme: this.settings.theme,
          onOpenLink: (target: string): void => { this.openChatLink(target); } })
      }
      this.sourcesSummary(message.id + ':summary', nativeSearchResults(message.sources ?? []))
    }
    if (message.status === 'error' && message.stopReason !== 'refusal' && this.replyNotice(message).text) {
      this.replyErrorNotice(message)
    }
    Row({ space: 8 }) {
      Row({ space: 6 }) {
        if (this.copyableReply(message)) {
          NativeMessageCopyButton({ text: this.copyableReply(message), locale: this.settings.locale })
        }
        if (this.assistantResponseText(message)) {
          Button({ type: ButtonType.Circle }) {
            if (this.readingId === message.id) {
              NativeReadAloudIndicator({ mode: this.readingState === 'playing' ? 'playing' : 'loading' })
            } else {
              Image($r('app.media.native_read_aloud')).width(16).height(16).draggable(false)
                .colorFilter(nativeIconTint($r('app.color.native_chat_action')))
            }
          }
          .id(`nuwa-read-aloud-${message.id}`).width(28).height(28).padding(0).backgroundColor(Color.Transparent)
          .clickEffect(NATIVE_ICON_CLICK_EFFECT)
          .accessibilityText(this.readingId === message.id ? this.label('停止朗读', 'Stop reading') :
            this.label('朗读', 'Read aloud'))
          .onClick(() => {
            triggerNativeHaptic('selection');
            this.readMessage(message);
          })
        }
        if (this.replyBillingFor(message) !== null) {
          Button({ type: ButtonType.Circle }) {
            NativeCoinsOutlineIcon({
              iconColor: this.isDarkEffective() ? '#ADB2B8' : '#81858C',
              iconSize: 16,
            })
          }
          .id(`nuwa-billing-${message.id}`).width(28).height(28).padding(0).backgroundColor(Color.Transparent)
          .clickEffect(NATIVE_ICON_CLICK_EFFECT)
          .accessibilityText(this.label('本轮消耗额度', 'Reply Cost'))
          .onClick(() => {
            triggerNativeHaptic('light');
            this.openReplyBilling(message);
          })
        }
      }
      .opacity(this.showMessageActions(message, index) ? 1 : 0)
      .onFocus(() => { this.messageActionsId = message.id; })
      if (this.canContinue(message)) {
        Button(this.label('继续生成', 'Continue'), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(28).fontSize(this.appFontSize(13)).border({ width: 1, color: $r('app.color.native_chat_stroke') })
          .clickEffect(NATIVE_PILL_CLICK_EFFECT)
          .enabled(this.canChangeVersion()).onClick(() => {
            triggerNativeHaptic('light');
            this.continueReply(message);
          })
      }
      this.branchControls(message)
      Blank().layoutWeight(1)
      Row() {
        this.iconButton($r('app.media.native_retry'), this.label('重新生成', 'Regenerate'), () => {
          triggerNativeHaptic('light');
          this.retry(message);
        },
          28, 16, $r('app.color.native_chat_action'), Color.Transparent,
          () => this.canChangeVersion() && message.stopReason !== 'refusal')
      }
      .opacity(this.showMessageActions(message, index) ? 1 : 0)
    }
    .width('100%').offset({ x: -6 }).padding({ top: 12, bottom: 10 })
  }

  private resetSettingsScroll(): void {
    try {
      this.settingsScroll.scrollEdge(Edge.Top);
    } catch {
      // 尚未挂载 Scroll 时忽略。
    }
  }

  private switchSettingsSection(section: string): void {
    this.settingsSection = section;
    this.resetSettingsScroll();
  }

  private openSettings(section: string = 'root'): void {
    this.dismissComposerTooltip();
    if (section === 'account') {
      this.prepareCredentialSettings();
    }
    void this.refreshBalance();
    this.switchSettingsSection(section);
    this.settingsDragOffset = 0;
    this.settingsVisible = true;
  }

  private returnToSettings(): void {
    if (this.signingOut || this.deletingSessions) return;
    triggerNativeHaptic('light');
    if (this.settingsSection === 'account') this.finishCredentialSettings();
    this.getUIContext().animateTo({ curve: nativeSpringCurve(0.28, 0.88) }, () => {
      this.switchSettingsSection('root');
    });
  }

  private closeSettings(): void {
    if (this.signingOut || this.deletingSessions) return;
    triggerNativeHaptic('light');
    if (this.settingsSection === 'account') this.finishCredentialSettings();
    this.settingsVisible = false;
  }

  private canDragSettings(): boolean {
    return !this.wide() && this.settingsVisible && !this.signingOut && !this.deletingSessions && !this.authorizing;
  }

  private trackSettingsTouch(event: TouchEvent, fromHeader: boolean): void {
    if (event.type === TouchType.Cancel || event.touches.length > 1) {
      this.settingsTouchDownAt = 0;
      this.settingsInnerScrolled = false;
      this.finishSettingsDrag();
    } else if (event.type === TouchType.Down) {
      this.settingsInnerScrolled = false;
      this.settingsTouchDownAt = this.canDragSettings() && event.touches.length === 1 &&
        (fromHeader || this.settingsScroll.currentOffset().yOffset <= 1) ? Date.now() : 0;
    }
  }

  private startSettingsDrag(event: GestureEvent, fromHeader: boolean): void {
    const eligible = fromHeader || (!this.settingsInnerScrolled &&
      event.offsetY > Math.abs(event.offsetX) * 1.15 &&
      this.settingsScroll.currentOffset().yOffset <= 1);
    this.settingsDragStartedAt = this.canDragSettings() && eligible ? this.settingsTouchDownAt : 0;
  }

  private updateSettingsDrag(event: GestureEvent): void {
    if (this.settingsDragStartedAt && this.canDragSettings()) {
      this.settingsDragOffset = Math.max(0, event.offsetY);
    }
  }

  private finishSettingsDrag(event?: GestureEvent): void {
    const startedAt = this.settingsDragStartedAt;
    this.settingsTouchDownAt = 0;
    this.settingsDragStartedAt = 0;
    if (event && startedAt && this.canDragSettings() &&
      (event.offsetY > 96 || event.offsetY / Math.max(1, Date.now() - startedAt) > 0.45)) {
      this.closeSettings();
    } else if (this.settingsDragOffset > 0) {
      this.getUIContext().animateTo({ curve: nativeSheetSpringCurve() }, () => { this.settingsDragOffset = 0; });
    }
  }

  private settingsSheetOptions(): SheetOptions {
    const wide = this.wide();
    const mobileHeight = Math.max(240, this.viewportHeight - (this.compact() ? 0 : 48));
    const opacity = 1 - Math.min(1, this.settingsDragOffset / Math.max(240, mobileHeight * 0.65));
    const visualOn = resolveHarmonyVisualTier(this.settings.visualEffectMode) === 'visual';
    return {
      preferType: wide ? SheetType.CENTER : SheetType.BOTTOM,
      width: wide ? 480 : undefined,
      height: wide ? Math.min(660, Math.max(280, this.viewportHeight - 40)) : mobileHeight,
      maskColor: wide ? undefined : Math.round(92 * opacity) * 0x1000000,
      blurStyle: visualOn ? BlurStyle.Thick : BlurStyle.NONE,
      backgroundColor: visualOn && isImmersiveMaterialAvailable()
        ? Color.Transparent
        : $r('app.color.native_chat_sidebar'),
      dragBar: false,
      showClose: false,
      onDisappear: (): void => {
        this.settingsTouchDownAt = 0;
        this.settingsDragStartedAt = 0;
        this.settingsDragOffset = 0;
      },
      onWillDismiss: (action: DismissSheetAction): void => {
        if (this.signingOut || this.deletingSessions || this.authorizing) return;
        if (action.reason === DismissReason.PRESS_BACK && this.settingsSection !== 'root') {
          this.returnToSettings();
          return;
        }
        if (this.settingsSection === 'account') this.finishCredentialSettings();
        action.dismiss();
      },
    };
  }

  private offerMigrationPrompt(): boolean {
    if (this.settings.migrationPromptHandled) return false;
    this.settingsVisible = false;
    this.migrationPromptVisible = true;
    return true;
  }

  private dismissMigrationPrompt(restoreSettings: boolean = true): void {
    this.migrationPromptVisible = false;
    this.settings.migrationPromptHandled = true;
    if (restoreSettings) this.restoreAuthorizationSettings();
    void this.saveSettings();
  }

  private async importChatHistory(fromPrompt: boolean = false, importedUri?: string): Promise<boolean> {
    if (!this.loaded) return false;
    if (this.backupBusy || this.signingOut || this.migrationInProgress) {
      this.toast(this.label('请等待当前操作结束后再导入', 'Wait for the current operation to finish before importing'));
      return false;
    }
    const settingsFile = !fromPrompt && !importedUri;
    this.backupBusy = true;
    try {
      const context = this.host();
      const onSelected = async (): Promise<boolean> => {
        if (fromPrompt) {
          this.migrationPromptVisible = false;
          return true;
        }
        const selected = await this.getUIContext().getPromptAction().showDialog({
          title: this.label('确认导入历史对话？', 'Import chat history?'),
          message: this.label('上传的历史对话将按会话 ID 增量合并到本地，已有对话不会被清空。',
            'The uploaded chat history will be merged into your local chats by session ID without clearing existing chats.'),
          buttons: [{ text: this.label('取消', 'Cancel'), color: '#61666B' },
            { text: this.label('确认导入', 'Import'), color: '#EC1313' }],
        }).catch(() => undefined);
        if (selected?.index !== 1) return false;
        this.historyImportResult = '';
        this.historyImportFailed = false;
        this.historyImportProgress = this.label('正在解析归档文件，请稍候…', 'Reading the ZIP archive…');
        return true;
      };
      const onProgress = (sessions: number, images: number): void => {
        this.historyImportProgress = images > 0 ?
          this.label(`正在导入：已读取 ${sessions} 个会话，${images} 个附件`,
            `Reading backup. ${sessions} chats and ${images} attachments read.`) :
          this.label(`正在导入：已读取 ${sessions} 个会话`, `Reading backup. ${sessions} chats read.`);
      };
      const onVerified = async (): Promise<void> => {
        this.stopVoice();
        const active = Array.from(this.replies);
        this.cancelAllReplies();
        await Promise.all(active.map((reply: NativeReply): Promise<void> => reply.completion ?? Promise.resolve()));
        await this.loadHistoryBodies();
      };
      let resolvedUri = importedUri;
      if (!resolvedUri) {
        const pickOpts = new picker.DocumentSelectOptions();
        pickOpts.maxSelectNumber = 1;
        pickOpts.fileSuffixFilters = ['备份与角色卡|.zip,.json,.nuwa,.png,.charx'];
        const picked = await new picker.DocumentViewPicker(context).select(pickOpts);
        if (!picked || !picked[0]) return false;
        resolvedUri = picked[0];
      }
      if (await this.tryImportStudioFileFromUri(resolvedUri)) {
        return true;
      }
      if (!importedUri && !await onSelected()) {
        return false;
      }
      const sessions = await this.backup.importFromUri(
        resolvedUri, context, onVerified, settingsFile ? onProgress : undefined
      );
      if (!sessions) return false;
      if (settingsFile) {
        this.historyImportProgress = this.label(`正在写入本地数据库（共 ${sessions.length} 个会话）…`,
          `Writing ${sessions.length} chats to the local database…`);
      }
      this.committingHistoryImport = true;
      const merged = await commitChatBackup(context, this.history, sessions,
        (state: NativeConversationState): Promise<void> => this.storage.saveConversations(context, state));
      await this.adoptHistoryImport(merged);
      if (fromPrompt) {
        this.dismissMigrationPrompt();
      }
      const count = merged.importedCount;
      const summary = this.label(`已导入 ${count} 个对话`, count === 1 ? 'Imported 1 chat' : `Imported ${count} chats`);
      if (settingsFile) {
        this.historyImportResult = summary;
      } else {
        this.toast(count ? summary : this.label('没有新增对话', 'No new chats to import'));
      }
      return true;
    } catch (error) {
      const storageFull = isBackupSpaceError(error as Error);
      const spaceMessage = this.label('设备存储空间不足，请清理空间后重试。', 'Free up storage space and try again.');
      if (settingsFile) {
        this.historyImportFailed = true;
        this.historyImportResult = error instanceof NativeHistoryPublishedError ? error.message :
          storageFull ? spaceMessage : this.label(
          '文件导入失败，可能是文件格式错误或使用了旧版的对话导出 ZIP 文件，请前往 DeepSeek 重新导出历史对话文件后再次导入。',
          'File import failed. The file format may be invalid, or the ZIP file may use an older chat export format. ' +
          'Please export your chat history from DeepSeek again and retry the import.');
      } else {
        this.toast(storageFull ? spaceMessage : (error as Error).message || this.label('文件导入失败', "Unable to import file"));
      }
      return false;
    } finally {
      if (settingsFile) this.historyImportProgress = '';
      this.committingHistoryImport = false;
      this.backupBusy = false;
      this.scheduleSearchIndexBackfill();
      this.trimConversationCache();
    }
  }

  private async exportChatHistory(): Promise<void> {
    if (!this.loaded || this.backupBusy) {
      return;
    }
    this.backupBusy = true;
    try {
      await this.loadHistoryBodies();
      const allSessions = this.historyWithPartialReplies().sessions;
      const skippedCorrupt = allSessions.filter((s: NativeConversation): boolean => s.unreadable === true).length;
      if (await this.backup.exportToPicker(this.host(), allSessions, this.settings.locale)) {
        this.toast(skippedCorrupt > 0
          ? this.label(`已导出历史对话（已跳过 ${skippedCorrupt} 个损坏对话）`,
              `Chat history exported (skipped ${skippedCorrupt} unreadable)`)
          : this.label('已导出历史对话', "Chat history exported"));
      }
    } catch (error) {
      const detail = (error as Error).message;
      if (detail === NATIVE_BACKUP_UNREADABLE_CONVERSATION) {
        this.toast(this.label('部分对话无法读取。请打开这些对话重试后再导出。',
          'Some chats could not be loaded. Open those chats and retry before exporting.'));
      } else {
        this.toast(isBackupSpaceError(error as Error) ?
          this.label('设备存储空间不足，请清理空间后重试。', 'Free up storage space and try again.') :
          detail || this.label('导出失败', "Export failed"));
      }
    } finally {
      this.backupBusy = false;
      this.trimConversationCache();
    }
  }

  private async reloadMigratedSettings(context: common.UIAbilityContext): Promise<void> {
    this.settings = await this.settingsStore.load(context);
    if (this.updateNotice) this.presentUpdate(this.updateNotice.update);
    if (this.settings.signedOut) {
      this.account = null;
      void this.balanceStore.clear(context);
      await saveNativeAccount(null).catch(() => {});
    } else {
      this.account = await loadNativeAccount();
    }
    if (this.account && !this.settings.apiKey &&
      !allowsKeylessNativeApi(this.settings.baseUrl, this.settings.protocol)) {
      this.settings.authMode = 'deepseek-account';
    }
    this.applyTheme();
    this.refreshVisualModifiers();
    setNativeHapticEnabled(this.settings.hapticFeedback);
    this.refreshSidebarHistory();
    void this.refreshBalance();
  }

  private async applyLegacyWebMigration(data: NativeLegacyWebData): Promise<void> {
    if (this.backupBusy || this.deletingSessions || this.migrationInProgress || this.replies.length > 0) {
      throw new Error('Legacy migration deferred while another operation is running');
    }
    const context = this.host();
    this.backupBusy = true;
    const storedDocuments: NativeAttachment[] = [];
    let committed = false;
    try {
      await migrateNativeLegacyPreferences(context, data.settings, this.settingsStore);
      await this.reloadMigratedSettings(context);
      if (data.archivePath) {
        const imported = await this.backup.importFromUri(data.archivePath, context);
        if (data.pins.length > 0) {
          const pinById = new Map<string, number>();
          for (const pin of data.pins) {
            if (pin?.id && typeof pin.pinnedAt === 'number' && Number.isFinite(pin.pinnedAt) && pin.pinnedAt > 0) {
              pinById.set(pin.id, pin.pinnedAt);
            }
          }
          for (const session of imported) {
            const pinnedAt = pinById.get(session.id);
            if (pinnedAt !== undefined) {
              session.pinnedAt = pinnedAt;
            }
          }
        }
        if (data.documents > 0) {
          const docIndexById = new Map<string, number>();
          for (let index = 0; index < data.documents; index++) {
            const doc = await data.document(index);
            if (doc.id && doc.size > 0 && !docIndexById.has(doc.id)) {
              docIndexById.set(doc.id, index);
            }
          }
          for (const session of imported) {
            for (const message of session.messages) {
              if (!message.files?.length) continue;
              for (let fileIndex = 0; fileIndex < message.files.length; fileIndex++) {
                const item = message.files[fileIndex];
                if (item.isImage || item.local) continue;
                const docIndex = docIndexById.get(item.archiveId ?? item.id);
                if (docIndex === undefined) continue;
                try {
                  const doc = await data.document(docIndex);
                  const stored = await this.attachments.storeOriginal(context, item, doc,
                    item.mimeType || attachmentMime(item.name));
                  storedDocuments.push(stored);
                  message.files[fileIndex] = stored;
                } catch {
                  // Keep attachment metadata if an individual legacy document cannot be copied.
                }
              }
            }
          }
        }
        await this.loadHistoryBodies();
        this.committingHistoryImport = true;
        const merged = await commitChatBackup(context, this.historyWithPartialReplies(), imported,
          (state: NativeConversationState): Promise<void> => this.storage.saveConversations(context, state));
        committed = true;
        await this.adoptHistoryImport(merged);
        this.committingHistoryImport = false;
        if (storedDocuments.length > 0) {
          const retainedIds = new Set<string>();
          for (const session of this.history.sessions) {
            for (const message of session.messages) {
              for (const file of message.files ?? []) {
                if (file.local) retainedIds.add(file.id);
              }
            }
          }
          for (const doc of storedDocuments) {
            if (!retainedIds.has(doc.id)) {
              await this.attachments.remove(context, doc).catch(() => {});
            }
          }
        }
      }
      await markNativeLegacyWebMigrationDone(context);
    } finally {
      if (!committed && storedDocuments.length > 0) {
        for (const doc of storedDocuments) {
          await this.attachments.remove(context, doc).catch(() => {});
        }
      }
      this.committingHistoryImport = false;
      this.backupBusy = false;
      this.scheduleSearchIndexBackfill();
      this.trimConversationCache();
    }
  }

  private async loadMigrationUsed(context: common.UIAbilityContext): Promise<void> {
    try {
      const store = await preferences.getPreferences(context, MIGRATION_PREFERENCES);
      this.migrationUsed = (await store.get(MIGRATION_USED_KEY, false)) === true;
    } catch {
      // Chat migration remains available if the preference cannot be read.
    }
  }

  private async markMigrationUsed(): Promise<void> {
    if (this.migrationUsed) return;
    this.migrationUsed = true;
    try {
      const store = await preferences.getPreferences(this.host(), MIGRATION_PREFERENCES);
      await store.put(MIGRATION_USED_KEY, true);
      await store.flush();
    } catch {
      // The current process still remembers that the migration was launched.
    }
  }

  private chooseHistoryMigration(): void {
    if (!this.loaded || this.migrationInProgress || this.migrationChoice || this.deleteNotice || this.updateNotice) return;
    if (this.backupBusy || this.replies.length > 0) {
      this.toast(this.label('请在回复结束后迁移', 'Migration is available after the reply finishes'));
      return;
    }
    if (this.migrationUsed || this.history.sessions.length > 0) {
      this.resizeMigrationChoice();
      this.migrationChoiceController.open();
    } else {
      void this.openHistoryMigration();
    }
  }

  private resizeMigrationChoice(): void {
    const compact = this.compact() || this.viewportHeight < 500;
    this.migrationChoice = {
      locale: this.settings.locale,
      fontScale: this.appFontScale(),
      compact,
      width: Math.max(1, Math.min(380, this.viewportWidth - (compact ? 16 : 32))),
      maxHeight: Math.max(1, this.viewportHeight - (compact ? 16 : 24)),
    };
  }

  private closeMigrationChoice(close: boolean = true): void {
    if (!this.migrationChoice) return;
    this.migrationChoice = null;
    if (close) this.migrationChoiceController.close();
  }

  private async openHistoryMigration(intent: NativeMigrationIntent = { clearSession: false, forceReExport: false }): Promise<void> {
    if (!this.loaded || this.migrationInProgress) return;
    if (this.backupBusy || this.replies.length > 0) {
      this.restoreAuthorizationSettings();
      this.toast(this.label('请在回复结束后迁移', 'Migration is available after the reply finishes'));
      return;
    }
    this.closeMigrationChoice();
    this.settingsVisible = false;
    this.migrationInProgress = true;
    try {
      await this.save();
      if (this.hasPendingHistorySave()) {
        this.migrationInProgress = false;
        this.historySaveError = true;
        this.restoreAuthorizationSettings();
        return;
      }
      await this.markMigrationUsed();
      this.migrationNavigationStarted = true;
      await this.getUIContext().getRouter().pushUrl({
        url: 'pages/HistoryMigration',
        params: { clearSession: intent.clearSession, forceReExport: intent.forceReExport },
      });
    } catch {
      this.migrationNavigationStarted = false;
      this.migrationPageWasHidden = false;
      this.migrationInProgress = false;
      this.restoreAuthorizationSettings();
      this.toast(this.label('无法打开历史迁移', "Unable to open chat migration"));
    }
  }

  private openShareImport(): void {
    if (!this.canModifyHistory()) {
      return;
    }
    this.shareInput = '';
    this.shareImportError = '';
    this.settingsVisible = false;
    this.shareImportVisible = true;
  }

  private closeShareImport(): void {
    if (!this.backupBusy) {
      this.shareImportVisible = false;
      this.openSettings('data');
    }
  }

  private async acceptShareImport(): Promise<void> {
    if (!this.shareInput.trim() || !this.canModifyHistory()) {
      return;
    }
    if (this.replies.length > 0) {
      this.shareImportError = this.label('请在回复结束后导入', 'Import is available after the reply finishes');
      return;
    }
    this.backupBusy = true;
    this.shareImportError = '';
    this.shareImportStage = this.label('正在识别链接…', 'Inspecting link…');
    let lateChanges = false;
    let downloadedArchivePath = '';
    try {
      const context = this.host();
      const ids = new Set<string>(this.history.sessions.map((session: NativeConversation): string => session.id));
      const result = await importNativeLink(context, this.shareInput, ids, (stage: string): void => {
        this.shareImportStage = stage;
      });
      if (result.kind === 'archive' && result.archivePath) {
        downloadedArchivePath = result.archivePath;
        const onVerified = async (): Promise<void> => {
          this.stopVoice();
          const active = Array.from(this.replies);
          this.cancelAllReplies();
          await Promise.all(active.map((reply: NativeReply): Promise<void> => reply.completion ?? Promise.resolve()));
          await this.loadHistoryBodies();
        };
        const sessions = await this.backup.importFromUri(fileUri.getUriFromPath(downloadedArchivePath), context, onVerified);
        if (!sessions || sessions.length === 0) {
          throw new Error(this.label('压缩包中没有可导入的对话记录', 'No chats found in the downloaded archive'));
        }
        this.committingHistoryImport = true;
        const merged = await commitChatBackup(context, this.history, sessions,
          (state: NativeConversationState): Promise<void> => this.storage.saveConversations(context, state));
        await this.adoptHistoryImport(merged);
        this.shareImportVisible = false;
        this.shareInput = '';
        this.settingsVisible = false;
        const count = merged.importedCount;
        this.toast(count ?
          this.label(`已导入 ${count} 个对话`, count === 1 ? 'Imported 1 chat' : `Imported ${count} chats`) :
          this.label('没有新增对话', 'No new chats to import'));
        return;
      }
      const imported = result.session;
      if (!imported) {
        throw new Error(this.label('该链接无法导入', 'Unable to import this link'));
      }
      const previous = this.history;
      const next = upsertConversation(previous, imported, true);
      this.committingHistoryImport = true;
      let pendingSync = false;
      try {
        await this.storage.saveConversations(context, next);
      } catch (error) {
        if (!(error instanceof NativeHistoryPublishedError)) throw error as Error;
        pendingSync = true;
      } finally {
        lateChanges = this.history !== previous;
      }
      this.rememberCurrentDraft();
      if (this.history.activeId !== imported.id) this.stopVoice();
      this.history = lateChanges ? upsertConversation(this.history, imported, true) : next;
      this.restoreDraft(imported.id);
      if (pendingSync) {
        await this.adoptHistoryImport({ history: this.history, importedCount: 1, pendingSync: true });
      }
      this.conversationCache.confirm(this.history.sessions, lateChanges ? new Set<string>([imported.id]) : undefined);
      this.shareImportVisible = false;
      this.shareInput = '';
      this.settingsVisible = false;
      this.scrollToLatest();
      this.toast(this.label('已导入 1 个对话', "Imported 1 chat"));
    } catch (error) {
      this.shareImportError = (error as Error).message || this.label('该链接无法导入，请检查链接是否有效', "Unable to import this link");
    } finally {
      if (downloadedArchivePath) {
        await fileIo.unlink(downloadedArchivePath).catch(() => {});
      }
      this.committingHistoryImport = false;
      this.backupBusy = false;
      this.scheduleSearchIndexBackfill();
      this.shareImportStage = '';
      if (lateChanges) void this.save();
      this.trimConversationCache();
    }
  }

  @Builder
  private shareImportDialog() {
    Column({ space: 14 }) {
      Text(this.label('通过 DeepSeek 链接导入', "Import from DeepSeek link")).fontSize(this.appFontSize(18)).fontWeight(FontWeight.Medium).width('100%')
        .fontColor($r('app.color.native_chat_primary'))
      TextArea({ text: this.shareInput, placeholder: this.label(
        '粘贴 DeepSeek 分享链接（如 chat.deepseek.com/share/...）或官方数据导出 ZIP 下载链接',
        'Paste a DeepSeek share link (e.g. chat.deepseek.com/share/…) or an official export ZIP download link') })
        .height(96).width('100%').fontSize(this.appFontSize(14)).enabled(!this.backupBusy).maxLength(4096).borderRadius(14)
        .backgroundColor($r('app.color.native_chat_field')).fontColor($r('app.color.native_chat_primary'))
        .onChange((text: string) => { this.shareInput = text; this.shareImportError = ''; })
      if (this.shareImportError) {
        Text(this.shareImportError).width('100%').fontColor($r('app.color.native_chat_error')).fontSize(this.appFontSize(13))
      }
      Row({ space: 8 }) {
        Button(this.label('取消', "Cancel"), { buttonStyle: ButtonStyleMode.TEXTUAL })
          .fontSize(this.appFontSize(14)).enabled(!this.backupBusy)
          .onClick(() => { this.closeShareImport(); })
        Button(this.backupBusy ? (this.shareImportStage || this.label('导入中…', "Importing…")) : this.label('确认导入', "Import"))
          .fontSize(this.appFontSize(14)).enabled(!this.backupBusy && !!this.shareInput.trim())
          .backgroundColor($r('app.color.native_chat_blue')).onClick(() => { void this.acceptShareImport(); })
      }
      .width('100%').justifyContent(FlexAlign.End)
    }
    .width('86%').constraintSize({ maxWidth: 440 }).padding(20).borderRadius(22)
    .attributeModifier(this.surfaceModifier)
    .transition(nativeDialogTransition())
  }

  private syncContinuationState(): void {
    if (!this.loaded) return;
    try {
      const active = this.session();
      updateNativeContinuationSnapshot(this.host(), {
        authenticated: this.authenticated(),
        activeSessionId: this.history.activeId,
        session: active && !active.unloaded && !active.unreadable ? active : null,
        draftText: this.draft,
        thinking: this.settings.thinking,
        search: this.settings.search,
      });
    } catch {
      // Host context may be unavailable during teardown.
    }
  }

  private handleContinuationSeq(): void {
    if (this.loaded) {
      void this.consumeContinuation();
    }
  }

  private async consumeContinuation(): Promise<void> {
    if (!this.loaded) return;
    const restored = takePendingNativeContinuation();
    if (!restored) return;
    const context = this.host();
    if (restored.session) {
      try {
        await this.loadHistoryBodies();
        const merged = mergeChatBackup(this.history, [restored.session]);
        const targetId = merged.history.sessions.some((s: NativeConversation): boolean => s.id === restored.session?.id)
          ? restored.session.id : (merged.history.sessions[merged.history.sessions.length - 1]?.id ?? null);
        this.history = selectConversation(merged.history, targetId);
        await this.save(context, false);
        if (!this.hasPendingHistorySave()) {
          this.conversationCache.confirm(this.history.sessions, new Set<string>(targetId ? [targetId] : []));
        }
      } catch {
        // Never poison this.history with unvalidated/unsaved continuation state on failure.
      }
    } else if (restored.activeSessionId && this.session(restored.activeSessionId)) {
      this.activate(restored.activeSessionId);
    }
    if (restored.draftText) {
      this.draft = restored.draftText;
      this.rememberCurrentDraft();
      this.scheduleDraftSave();
    }
    if (this.settings.thinking !== restored.thinking || this.settings.search !== restored.search) {
      this.settings.thinking = restored.thinking;
      this.settings.search = restored.search;
      void this.saveSettings();
    }
    this.scrollToLatest();
    this.syncContinuationState();
    triggerNativeHaptic('medium');
    this.toast(this.label('已从其他鸿蒙设备接续当前对话', 'Continued chat from your other HarmonyOS device'));
  }

  private handleIncomingShareSeq(): void {
    if (this.loaded) {
      void this.consumeIncomingShares();
    }
  }

  private async consumeIncomingShares(): Promise<void> {
    if (!this.loaded) return;
    const payloads = takePendingIncomingSharePayloads();
    if (payloads.length === 0) return;
    for (let i = 0; i < payloads.length; i++) {
      const payload = payloads[i];
      if (payload.archiveUri || payload.shareLinkUrl) {
        this.incomingChoice = payload;
        for (let j = i + 1; j < payloads.length; j++) {
          publishIncomingSharePayload(payloads[j]);
        }
        return;
      }
      if (payload.text.trim()) {
        this.draft = this.draft.trim() ? `${this.draft}\n${payload.text.trim()}` : payload.text.trim();
        this.rememberCurrentDraft();
        this.scheduleDraftSave();
        this.syncContinuationState();
      }
      if (payload.uris.length > 0) {
        await this.acceptExternalAttachmentUris(payload.uris);
      }
    }
  }

  private async acceptExternalAttachmentUris(uris: string[]): Promise<void> {
    if (uris.length === 0) return;
    if (!this.authenticated()) {
      this.toast(this.label('请先完成 API 配置后再添加附件', 'Configure an API credential before adding attachments'));
      return;
    }
    if (this.attachmentIntakeDraftId !== null || !this.canModifyHistory() || this.session()?.unreadable) {
      return;
    }
    const config = this.requestConfig();
    const geminiMode = !config.accountToken && config.protocol === 'gemini';
    const openAIMode = !config.accountToken && (config.protocol === 'openai' || !config.protocol);
    const id = this.history.activeId ?? '';
    const context = this.host();
    const binding = this.settings.attachmentBinding;
    this.attachmentIntakeDraftId = id;
    try {
      let items = await this.attachments.importUris(context, uris, this.draftItems(id).length, config);
      if (!this.canModifyHistory() || !this.authenticated() ||
        this.settings.attachmentBinding !== binding || (id && !this.session(id))) {
        await Promise.all(items.map((file: NativeAttachment): Promise<void> => this.attachments.remove(context, file).catch(() => {})));
        return;
      }
      const openAICap = openAIMode ? getNativeOpenAIFileCapability(config.baseUrl) : 'unknown';
      if (openAIMode && openAICap === 'unsupported' && items.length > 0) {
        const unsupportedDocs = items.filter((file: NativeAttachment): boolean =>
          !file.isImage && !canInlineNativeTextFile(file.name, file.size));
        if (unsupportedDocs.length > 0) {
          await Promise.all(unsupportedDocs.map((file: NativeAttachment): Promise<void> => this.attachments.remove(context, file).catch(() => {})));
          items = items.filter((file: NativeAttachment): boolean =>
            file.isImage || canInlineNativeTextFile(file.name, file.size));
          this.toast(this.label(
            '当前接口暂不支持文件上传解析，仅支持图片及 200KB 以内纯文本/代码文件，或切换为支持 Files API 的接口',
            'This endpoint does not support file uploads. Only images and plain text/code files <= 200KB are supported here.'
          ));
        }
      }
      if (!items.length) {
        if (!openAIMode) {
          this.toast(this.label('接收的内容中没有可用附件', 'No usable files were received'));
        }
        return;
      }
      const drafts: NativeDraftAttachment[] = [];
      const toUpload: NativeAttachment[] = [];
      for (const item of items) {
        const localReady = geminiMode ||
          (openAIMode && (openAICap === 'unsupported' || (openAICap === 'unknown' && item.isImage)));
        drafts.push({ item, state: localReady ? 'ready' : 'uploading', error: '' });
        if (!localReady) {
          toUpload.push(item);
        }
      }
      this.updateDraftItems(id, [...this.draftItems(id), ...drafts]);
      toUpload.forEach((item: NativeAttachment) => { void this.uploadDraftFile(id, item); });
      triggerNativeHaptic('light');
    } catch (error) {
      this.toast(error instanceof NativeAttachmentValidationError ? this.attachmentValidationMessage(error) :
        (error as Error).message || this.label('添加附件失败', 'Unable to add attachments'));
    } finally {
      this.attachmentIntakeDraftId = null;
    }
  }

  private handleCollaborationMedia(stateCode: number, bufferType: string, buffer: ArrayBuffer): void {
    if (stateCode !== 0 || !buffer || buffer.byteLength <= 0) {
      return;
    }
    void saveCollaborationBufferToUri(this.host(), bufferType, buffer).then(async (uri: string): Promise<void> => {
      await this.acceptExternalAttachmentUris([uri]);
      this.toast(this.label('已从协同设备导入图片', 'Imported image from collaborating device'));
    }).catch(() => {
      this.toast(this.label('跨端媒体接收失败', 'Unable to receive cross-device media'));
    });
  }

  private async loadSessionForShare(id: string): Promise<NativeConversation | null> {
    let target = this.session(id);
    if (!target) return null;
    if (target.unloaded) {
      try {
        const loaded = await this.storage.loadConversation(this.host(), id, true, true);
        this.history = upsertConversation(this.history, loaded);
        this.conversationCache.confirm(this.history.sessions, new Set<string>([id]));
        target = loaded;
      } catch {
        return null;
      }
    }
    if (target.unreadable || visibleMessages(target).length === 0) {
      return null;
    }
    return target;
  }

  private async prepareActiveSessionForShare(): Promise<NativeConversation | null> {
    if (!this.loaded || !this.authenticated() || !this.history.activeId) {
      return null;
    }
    return this.loadSessionForShare(this.history.activeId);
  }

  private async shareSessionById(id: string): Promise<void> {
    if (!this.loaded || this.backupBusy) return;
    this.backupBusy = true;
    try {
      const target = await this.loadSessionForShare(id);
      if (!target) {
        this.toast(this.label('该对话暂时没有可分享的内容', 'This chat has no shareable messages yet'));
        return;
      }
      await shareSessionWithSystemPanel(this.host(), this.backup, target, this.settings.locale);
    } catch (error) {
      this.toast((error as Error).message || this.label('分享对话失败', 'Unable to share chat'));
    } finally {
      this.backupBusy = false;
      this.trimConversationCache();
    }
  }

  private async shareActiveSession(): Promise<void> {
    if (!this.history.activeId) return;
    await this.shareSessionById(this.history.activeId);
  }

  @Builder
  private incomingChoiceDialog() {
    if (this.incomingChoice) {
      Column({ space: 14 }) {
        Text(this.incomingChoice.archiveUri
          ? this.label('收到对话归档文件', 'Received archive file')
          : this.label('收到 DeepSeek 分享链接', 'Received DeepSeek share link'))
          .fontSize(this.appFontSize(18)).fontWeight(FontWeight.Medium).width('100%')
          .fontColor($r('app.color.native_chat_primary'))
        Text(this.incomingChoice.archiveUri
          ? this.label('请选择将此文件导入为 Nuwa 历史对话，还是作为附件直接开始对话。',
            'Choose whether to import this file into Nuwa chat history or attach it to a chat.')
          : this.label('请选择直接导入这段分享对话，或把链接粘贴到输入框继续提问。',
            'Choose whether to import this shared chat directly or paste the link into your composer.'))
          .fontSize(this.appFontSize(14)).lineHeight(this.appFontSize(20)).width('100%')
          .fontColor($r('app.color.native_chat_secondary'))
        Column({ space: 10 }) {
          Button(this.incomingChoice.archiveUri
            ? this.label('导入历史对话', 'Import chat history')
            : this.label('导入分享对话', 'Import shared chat'), { type: ButtonType.Capsule })
            .width('100%').height(44).fontSize(this.appFontSize(15)).fontWeight(FontWeight.Medium)
            .backgroundColor($r('app.color.native_chat_blue')).fontColor(Color.White)
            .clickEffect(NATIVE_PILL_CLICK_EFFECT)
            .onClick(() => {
              const choice = this.incomingChoice;
              this.incomingChoice = null;
              if (!choice) return;
              triggerNativeHaptic('light');
              if (choice.archiveUri) {
                void this.importChatHistory(false, choice.archiveUri);
              } else if (choice.shareLinkUrl) {
                this.shareInput = choice.shareLinkUrl;
                void this.acceptShareImport();
              }
            })
          Button(this.incomingChoice.archiveUri
            ? this.label('作为附件对话', 'Use as chat attachment')
            : this.label('粘贴到输入框', 'Paste into composer'), { type: ButtonType.Capsule })
            .width('100%').height(44).fontSize(this.appFontSize(15)).fontWeight(FontWeight.Medium)
            .backgroundColor($r('app.color.native_chat_field')).fontColor($r('app.color.native_chat_primary'))
            .clickEffect(NATIVE_PILL_CLICK_EFFECT)
            .onClick(() => {
              const choice = this.incomingChoice;
              this.incomingChoice = null;
              if (!choice) return;
              triggerNativeHaptic('light');
              if (choice.archiveUri) {
                const uris = [choice.archiveUri, ...choice.uris];
                void this.acceptExternalAttachmentUris(uris);
              } else if (choice.text.trim()) {
                this.draft = this.draft.trim() ? `${this.draft}\n${choice.text.trim()}` : choice.text.trim();
                this.rememberCurrentDraft();
                this.syncContinuationState();
              }
            })
          Button(this.label('取消', 'Cancel'), { buttonStyle: ButtonStyleMode.TEXTUAL })
            .width('100%').height(38).fontSize(this.appFontSize(14))
            .fontColor($r('app.color.native_chat_secondary'))
            .onClick(() => { this.incomingChoice = null; })
        }
        .width('100%')
      }
      .width('86%').constraintSize({ maxWidth: 400 }).padding(20).borderRadius(24)
      .attributeModifier(this.surfaceModifier)
      .transition(nativeDialogTransition())
    }
  }

  private archivedReplyTemplate(message: NativeConversationMessage): string {
    const session = this.session();
    return session ? nativeArchivedReplyTemplate(session, message.id) ?? '' : '';
  }

  private async startUpdateChecks(): Promise<void> {
    try {
      this.updatePreferences = await this.updateSchedule.load(this.host());
      this.pendingUpdate = this.updatePreferences.pendingUpdate ?? null;
    } catch {
      // Update checks remain available if the schedule could not be restored.
    }
    if (this.updateTimer < 0) {
      this.updateTimer = setInterval(() => {
        if (this.visible) {
          void this.checkUpdate(true, false);
        }
      }, UPDATE_POLL_MS);
      await this.resumeUpdateChecks(true);
    }
  }

  private async resumeUpdateChecks(force: boolean = false): Promise<void> {
    if (this.pendingUpdate && this.visible && !this.updateNotice && !this.deleteNotice && !this.migrationChoice &&
      !this.checkingUpdate &&
      !this.authorizing && !this.backupBusy && !this.signingOut &&
      !isUpdateSnoozed(this.pendingUpdate, this.updatePreferences, Date.now())) {
      this.presentUpdate(this.pendingUpdate);
    }
    if (force || Date.now() - this.updatePreferences.checkAt >= UPDATE_RESUME_MS) {
      await this.checkUpdate(true);
    }
  }

  private presentUpdate(update: NativeUpdateCheck): void {
    const open = this.updateNotice !== null;
    const compact = this.compact();
    this.updateNotice = {
      update,
      locale: this.settings.locale,
      fontScale: this.appFontScale(),
      compact,
      width: Math.max(1, Math.min(400, this.viewportWidth - (compact ? 16 : 32))),
      maxHeight: Math.max(1, this.viewportHeight - (compact ? 16 : 24)),
    };
    if (!open) this.updateNoticeController.open();
  }

  private closeUpdateNotice(snooze: boolean, close: boolean = true): void {
    const update = this.updateNotice?.update;
    if (!update) return;
    this.updateNotice = null;
    if (close) this.updateNoticeController.close();
    if (snooze) {
      this.updatePreferences.dismissedVersion = update.latestVersion;
      this.updatePreferences.dismissedAt = Date.now();
      void this.updateSchedule.dismissed(this.host(), update.latestVersion, this.updatePreferences.dismissedAt)
        .catch(() => {});
    }
  }

  private openUpdateDestination(): void {
    const update = this.updateNotice?.update;
    if (!update) return;
    this.closeUpdateNotice(false);
    void this.openLink(update.appGalleryUrl ?? update.downloadUrl ?? update.releaseUrl);
  }

  private async checkUpdate(silent: boolean = false, prompt: boolean = true): Promise<void> {
    if (this.checkingUpdate) {
      return;
    }
    this.checkingUpdate = true;
    try {
      const update = await checkNativeUpdate();
      this.updatePreferences.checkAt = Date.now();
      void this.updateSchedule.checked(this.host(), this.updatePreferences.checkAt, update).catch(() => {});
      this.pendingUpdate = update.hasUpdate ? update : null;
      if (!update.hasUpdate) {
        this.closeUpdateNotice(false);
        if (!silent) {
          this.toast(this.label('当前已是最新版本', "You're using the latest version"));
        }
        return;
      }
      if (!this.deleteNotice && !this.migrationChoice && (this.updateNotice || !silent ||
        (prompt && this.visible && !this.authorizing && !this.backupBusy && !this.signingOut &&
          !isUpdateSnoozed(update, this.updatePreferences, Date.now())))) {
        this.presentUpdate(update);
      }
    } catch {
      if (!silent) {
        this.toast(this.label('检查更新失败，请稍后重试', "Unable to check for updates. Please try again later."));
      }
    } finally {
      this.checkingUpdate = false;
    }
  }

  private async loadReleaseNotes(): Promise<void> {
    if (this.notesLoading) {
      return;
    }
    this.notesLoading = true;
    this.notesError = false;
    try {
      this.releaseNotes = await fetchNativeReleaseHistory();
    } catch {
      this.notesError = true;
    } finally {
      this.notesLoading = false;
    }
  }

  @Builder
  private releaseNotesPage() {
    if (this.notesLoading) {
      LoadingProgress().width(26).height(26).color($r('app.color.native_chat_blue'))
    } else if (this.notesError) {
      Text(this.label('加载更新日志失败，请稍后重试', "Unable to load release notes. Please try again later.")).width('100%').fontColor($r('app.color.native_chat_secondary'))
      Button(this.label('重试', "Retry"), { buttonStyle: ButtonStyleMode.TEXTUAL })
        .fontSize(this.appFontSize(14)).onClick(() => { void this.loadReleaseNotes(); })
    } else if (!this.releaseNotes.length) {
      Text(this.label('暂无历史版本记录', "No release history")).width('100%').fontColor($r('app.color.native_chat_secondary'))
    } else {
      ForEach(this.releaseNotes, (release: NativeReleaseHistoryItem) => {
        Column({ space: 10 }) {
          Row() {
            Text(`v${release.version}`).fontSize(this.appFontSize(16)).fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.native_chat_primary')).layoutWeight(1)
            Text(release.createdAt.slice(0, 10)).fontSize(this.appFontSize(12)).fontColor($r('app.color.native_chat_secondary'))
          }
          .width('100%')
          Text(release.changelog || this.label('包含体验优化与问题修复。', 'Includes improvements and bug fixes.'))
            .width('100%').fontSize(this.appFontSize(14)).lineHeight(22)
            .fontColor($r('app.color.native_chat_secondary')).copyOption(CopyOptions.LocalDevice)
        }
        .width('100%').padding(16).borderRadius(16).backgroundColor($r('app.color.native_chat_surface'))
      }, (release: NativeReleaseHistoryItem): string => release.id)
    }
  }

  private settingsTitle(): string {
    switch (this.settingsSection) {
      case 'account': return this.label('账号管理', "Account management");
      case 'balance': return this.label('余额与套餐', 'Balance & Plans');
      case 'data': return this.label('数据管理', "Data management");
      case 'notes': return this.label('更新日志', "Release notes");
      case 'feedback': return this.label('日志上报与问题反馈', 'Issue Feedback and Diagnostics');
      default: return this.label('设置', "Settings");
    }
  }

  @Builder
  private settingsLabel(title: () => string) {
    Text(title()).width('100%').fontSize(this.appFontSize(12)).fontColor($r('app.color.native_chat_secondary')).padding({ left: 9, bottom: 4 })
  }

  @Builder
  private settingsIcon(icon: Resource) {
    Image(icon).width(20).height(20).colorFilter(nativeIconTint($r('app.color.native_chat_primary')))
      .draggable(false).accessibilityLevel('no')
  }

  private lowBalance(): boolean {
    return !!this.balance && (!this.balance.isAvailable || Number(this.balance.totalBalance) <= 0);
  }

  @Builder
  private settingsRow(icon: Resource, title: () => string, value: () => string, click: () => void,
    enabled: () => boolean = () => true, showsBalance: boolean = false) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 12 }) {
        this.settingsIcon(icon)
        Text(title()).layoutWeight(1).fontSize(this.appFontSize(15)).fontColor($r('app.color.native_chat_primary'))
        if (showsBalance && this.visibleBalanceFormatted().length > 0) {
          Text(this.visibleBalanceFormatted()).fontSize(this.appFontSize(13)).fontWeight(FontWeight.Medium)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).constraintSize({ maxWidth: '48%' })
            .padding({ left: 8, right: 8, top: 2, bottom: 2 }).borderRadius(100)
            .fontColor(this.lowBalance() ? $r('app.color.native_settings_balance_low') :
              $r('app.color.native_settings_balance'))
            .backgroundColor(this.lowBalance() ? $r('app.color.native_settings_balance_low_bg') :
              $r('app.color.native_settings_balance_bg'))
        } else if (value()) {
          Text(value()).fontSize(this.appFontSize(14)).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            .constraintSize({ maxWidth: '48%' }).fontColor($r('app.color.native_chat_secondary'))
        }
        Image($r('app.media.native_chevron_right')).width(14).height(14).colorFilter(nativeIconTint($r('app.color.native_chat_caption')))
          .draggable(false).accessibilityLevel('no')
      }
      .width('100%').constraintSize({ minHeight: 50 }).padding({ left: 16, right: 16, top: 8, bottom: 8 })
    }
    .width('100%').padding(0).borderRadius(0).backgroundColor(Color.Transparent).enabled(enabled()).onClick(() => {
      triggerNativeHaptic('light');
      click();
    })
  }

  private setLocation(location: NativeUserLocation | null): void {
    this.settings.location = location;
    void this.saveSettings('location');
  }

  @Builder
  private locationSelect(options: () => NativeLocationOption[], current: () => string, placeholder: () => string,
    onSelect: (code: string) => void) {
    Select(options().length > 0 ?
      options().map<SelectOption>((option: NativeLocationOption): SelectOption => ({ value: option.name })) :
      [{ value: placeholder() }])
      .font({ size: this.appFontSize(14) })
      .optionFont({ size: this.appFontSize(14) })
      .selectedOptionFont({ size: this.appFontSize(14) })
      .selected(options().findIndex((option: NativeLocationOption): boolean => option.code === current()))
      .value(options().find((option: NativeLocationOption): boolean => option.code === current())?.name ?? placeholder())
      .enabled(options().length > 0)
      .accessibilityText(placeholder())
      .onSelect((index: number) => { onSelect(options()[index]?.code ?? ''); })
  }

  @Builder
  private locationRows() {
    Column({ space: 8 }) {
      Row({ space: 12 }) {
        this.settingsIcon($r('app.media.native_settings_location'))
        Text(this.label('位置', 'Location')).layoutWeight(1).fontSize(this.appFontSize(15))
          .fontColor($r('app.color.native_chat_primary'))
        if (this.settings.location) {
          Button(this.label('清除', 'Clear'), { buttonStyle: ButtonStyleMode.TEXTUAL })
            .fontSize(this.appFontSize(13)).onClick(() => { this.setLocation(null); })
        }
      }
      .width('100%')
      Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(6) } }) {
        if (usesChineseLocationPicker()) {
          this.locationSelect(nativeProvinceOptions, () => this.settings.location?.province ?? '',
            () => this.label('选择省份或地区', 'Select province or region'), (province: string): void => {
              if (province) this.setLocation({ region: 'CN', province });
            })
          this.locationSelect(() => nativeCityOptions(this.settings.location?.province ?? ''),
            () => this.settings.location?.city ?? '', () => this.label('选择城市', 'Select city'), (city: string): void => {
              const province = this.settings.location?.province;
              if (province && city) this.setLocation({ region: 'CN', province, city });
            })
        } else {
          this.locationSelect(() => nativeRegionOptions(this.settings.locale), () => this.settings.location?.region ?? '',
            () => this.label('选择国家或地区', 'Select country or region'), (region: string): void => {
              if (region) this.setLocation({ region });
            })
        }
      }
      Text(this.label('用于让回答参考你选择的位置。', 'Replies can use the location you select.'))
        .width('100%').fontSize(this.appFontSize(12)).fontColor($r('app.color.native_chat_secondary'))
    }
    .width('100%').alignItems(HorizontalAlign.Start).padding({ top: 12, bottom: 12, left: 16, right: 16 })
  }

  @Builder
  private settingsRoot() {
    this.settingsLabel(() => this.label('账户', 'Account'))
    Column() {
      this.settingsRow($r('app.media.native_settings_account'), () => this.label('账号管理', 'Account management'), () =>
        this.accountToken() ? this.account?.label ?? this.label('DeepSeek API 账号', 'DeepSeek API account') :
          (this.isUsingRankAIFree()
            ? (rankChordDisplayName(this.rcSession?.user) || this.label('RankChord 账号', 'RankChord Account'))
            : this.settings.model),
        () => { this.openSettings('account'); })
      Divider().color($r('app.color.native_chat_stroke'))
      this.settingsRow($r('app.media.native_settings_wallet'), () => this.label('API 余额', 'API balance'),
        () => (this.isUsingRankAIFree() && !this.shouldShowRankAIGiftUi())
          ? this.label('免费使用中', 'Free') : this.label('前往充值', 'Top up'),
        () => {
          if (this.isUsingRankAIFree()) {
            this.switchSettingsSection('balance');
            return;
          }
          void this.openLink('https://platform.deepseek.com/top_up');
        },
        () => true, true)
      Divider().color($r('app.color.native_chat_stroke'))
      this.settingsRow($r('app.media.native_settings_data'), () => this.label('数据管理', 'Data management'),
        () => this.loaded ? this.label(`${this.history.sessions.length} 条对话`,
          this.history.sessions.length === 1 ? '1 chat' : `${this.history.sessions.length} chats`) : '',
        () => { this.switchSettingsSection('data'); }, () => this.loaded)
    }
    .width('100%').borderRadius(16).clip(true).backgroundColor($r('app.color.native_chat_surface'))
    this.settingsLabel(() => this.label('应用', 'App'))
    Column() {
      Row({ space: 12 }) {
        this.settingsIcon($r('app.media.native_settings_language'))
        Text(this.label('语言', 'Language')).layoutWeight(1).fontSize(this.appFontSize(15)).fontColor($r('app.color.native_chat_primary'))
        Select([{ value: '简体中文' }, { value: 'English' }])
          .font({ size: this.appFontSize(14) })
          .optionFont({ size: this.appFontSize(14) })
          .selectedOptionFont({ size: this.appFontSize(14) })
          .selected(this.settings.locale === 'en-US' ? 1 : 0)
          .value(this.settings.locale === 'en-US' ? 'English' : '简体中文')
          .accessibilityText(this.label('语言', 'Language'))
          .onSelect((index: number) => {
            triggerNativeHaptic('selection');
            this.settings.locale = index === 1 ? 'en-US' : 'zh-CN';
            void this.refreshBalance(true);
            void this.saveSettings('locale');
          })
      }
      .width('100%').constraintSize({ minHeight: 50 }).padding({ left: 16, right: 16, top: 4, bottom: 4 })
      Divider().color($r('app.color.native_chat_stroke'))
      Row({ space: 12 }) {
        this.settingsIcon($r('app.media.native_settings_theme'))
        Text(this.label('外观', "Theme")).layoutWeight(1).fontSize(this.appFontSize(15)).fontColor($r('app.color.native_chat_primary'))
        Select([{ value: this.label('系统', "System") }, { value: this.label('浅色', "Light") }, { value: this.label('深色', "Dark") }])
          .font({ size: this.appFontSize(14) })
          .optionFont({ size: this.appFontSize(14) })
          .selectedOptionFont({ size: this.appFontSize(14) })
          .selected(this.settings.theme === 'dark' ? 2 : this.settings.theme === 'light' ? 1 : 0)
          .value(this.settings.theme === 'dark' ? this.label('深色', "Dark") : this.settings.theme === 'light' ? this.label('浅色', "Light") : this.label('系统', "System"))
          .accessibilityText(this.label('外观', 'Theme'))
          .onSelect((index: number) => {
            triggerNativeHaptic('selection');
            this.settings.theme = index === 2 ? 'dark' : index === 1 ? 'light' : 'system';
            this.applyTheme();
            void this.saveSettings();
          })
      }
      .width('100%').constraintSize({ minHeight: 50 }).padding({ left: 16, right: 16, top: 4, bottom: 4 })
      Divider().color($r('app.color.native_chat_stroke'))
      Column({ space: 8 }) {
        Row({ space: 10 }) {
          NativeThinkingSparkles({
            animating: false,
            iconSize: 20,
            dark: this.settings.theme === 'dark',
          })
          Text(this.label('动效与视效', 'Motion & Visuals'))
            .layoutWeight(1)
            .fontSize(this.appFontSize(15))
            .fontColor($r('app.color.native_chat_primary'))
          Text(resolveHarmonyVisualTier(this.settings.visualEffectMode) === 'visual'
            ? this.label('当前：视效', 'Active: Visual')
            : this.label('当前：流畅', 'Active: Smooth'))
            .fontSize(this.appFontSize(11))
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.native_chat_blue_text'))
            .backgroundColor($r('app.color.native_chat_selected'))
            .padding({ left: 8, right: 8, top: 2, bottom: 2 })
            .borderRadius(999)
        }
        .width('100%')

        Row({ space: 4 }) {
          ForEach(['auto', 'smooth', 'visual'] as NativeVisualEffectMode[], (mode: NativeVisualEffectMode) => {
            Button({ type: ButtonType.Capsule }) {
              Text(mode === 'auto'
                ? this.label('自动', 'Auto')
                : (mode === 'smooth' ? this.label('流畅', 'Smooth') : this.label('视效', 'Visual')))
                .fontSize(this.appFontSize(13))
                .fontWeight(this.settings.visualEffectMode === mode ? FontWeight.Medium : FontWeight.Normal)
                .fontColor(this.settings.visualEffectMode === mode
                  ? Color.White
                  : $r('app.color.native_chat_primary'))
            }
            .layoutWeight(1)
            .height(32)
            .backgroundColor(this.settings.visualEffectMode === mode
              ? $r('app.color.native_chat_blue')
              : Color.Transparent)
            .clickEffect(NATIVE_PILL_CLICK_EFFECT)
            .onClick(() => {
              triggerNativeHaptic('selection');
              this.getUIContext().animateTo({ curve: nativeSpringCurve(0.24, 0.86) }, () => {
                this.setVisualEffectMode(mode);
              });
            })
          }, (mode: NativeVisualEffectMode): string => `${mode}:${this.visualTierRevision}`)
        }
        .width('100%')
        .padding(3)
        .borderRadius(999)
        .backgroundColor($r('app.color.native_chat_field'))

        Text(this.settings.visualEffectMode === 'smooth'
          ? this.label(
            '已关闭实时玻璃模糊、投影与 3D 抽屉缩放，以零离屏开销保持最高帧率与清脆触控回弹',
            'Disables live backdrop blurs, drop shadows, and 3D drawer scaling for maximum FPS and crisp tactile bounce.'
          )
          : (this.settings.visualEffectMode === 'visual'
            ? this.label(
              '始终启用沉浸光感毛玻璃、微光阴影与 3D 抽屉层次转场',
              'Always enables Immersive Light glass blur, specular highlights, and 3D drawer depth transitions.'
            )
            : this.label(
              '根据设备内存与负载智能调节：8GB 及以下或低内存压力时自动切换为流畅模式',
              'Adapts automatically: switches to zero-blur Smooth mode on <=8GB RAM or under memory pressure.'
            )))
          .width('100%')
          .fontSize(this.appFontSize(12))
          .lineHeight(this.appFontSize(17))
          .fontColor($r('app.color.native_chat_secondary'))
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 12, bottom: 12 })
      Divider().color($r('app.color.native_chat_stroke'))
      Row({ space: 12 }) {
        this.settingsIcon($r('app.media.native_settings_font_size'))
        Text(this.label('字体大小', "Font size")).layoutWeight(1).fontSize(this.appFontSize(15)).fontColor($r('app.color.native_chat_primary'))
        Select([
          { value: this.label('跟随系统', 'Follow System') },
          { value: '12px' },
          { value: '14px' },
          { value: this.label('16px（默认）', "16px (default)") },
          { value: '18px' },
          { value: '20px' },
          { value: '22px' },
        ])
          .font({ size: this.appFontSize(14) })
          .optionFont({ size: this.appFontSize(14) })
          .selectedOptionFont({ size: this.appFontSize(14) })
          .selected(this.settings.followSystemFontSize ? 0 : (Math.max(0, NATIVE_CHAT_FONT_SIZES.indexOf(this.settings.chatFontSize)) + 1))
          .value(this.settings.followSystemFontSize
            ? this.label('跟随系统', 'Follow System')
            : (this.settings.chatFontSize === 16 ? this.label('16px（默认）', "16px (default)") : `${this.settings.chatFontSize}px`))
          .accessibilityText(this.label('字体大小', 'Font size'))
          .onSelect((index: number) => {
            triggerNativeHaptic('selection');
            if (index === 0) {
              this.settings.followSystemFontSize = true;
            } else {
              this.settings.followSystemFontSize = false;
              this.settings.chatFontSize = NATIVE_CHAT_FONT_SIZES[index - 1] ?? 16;
            }
            void this.saveSettings();
          })
      }
      .width('100%').constraintSize({ minHeight: 50 }).padding({ left: 16, right: 16, top: 4, bottom: 4 })
      Divider().color($r('app.color.native_chat_stroke'))
      Row({ space: 12 }) {
        this.settingsIcon($r('app.media.native_think'))
        Text(this.label('思考过程全程展开', 'Always expand thinking'))
          .layoutWeight(1).fontSize(this.appFontSize(15)).fontColor($r('app.color.native_chat_primary'))
        Toggle({ type: ToggleType.Switch, isOn: this.settings.alwaysExpandThinking })
          .selectedColor($r('app.color.native_chat_blue'))
          .accessibilityText(this.label('思考过程全程展开', 'Always expand thinking'))
          .onChange((isOn: boolean) => {
            if (this.settings.alwaysExpandThinking === isOn) return;
            this.settings.alwaysExpandThinking = isOn;
            void this.saveSettings();
          })
      }
      .width('100%').constraintSize({ minHeight: 50 }).padding({ left: 16, right: 16, top: 4, bottom: 4 })
      Divider().color($r('app.color.native_chat_stroke'))
      Row({ space: 12 }) {
        SymbolGlyph($r('sys.symbol.rectangle_portrait_wave_2'))
          .fontSize(20).fontWeight(FontWeight.Regular)
          .fontColor([$r('app.color.native_chat_primary')])
          .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          .width(20).height(20).accessibilityLevel('no')
        Text(this.label('触感反馈', 'Haptic feedback'))
          .layoutWeight(1).fontSize(this.appFontSize(15)).fontColor($r('app.color.native_chat_primary'))
        Toggle({ type: ToggleType.Switch, isOn: this.settings.hapticFeedback })
          .selectedColor($r('app.color.native_chat_blue'))
          .accessibilityText(this.label('触感反馈', 'Haptic feedback'))
          .onChange((isOn: boolean) => {
            if (this.settings.hapticFeedback === isOn) return;
            this.settings.hapticFeedback = isOn;
            setNativeHapticEnabled(isOn);
            if (isOn) {
              triggerNativeHaptic('selection');
            }
            void this.saveSettings();
          })
      }
      .width('100%').constraintSize({ minHeight: 50 }).padding({ left: 16, right: 16, top: 4, bottom: 4 })
      Divider().color($r('app.color.native_chat_stroke'))
      Row({ space: 12 }) {
        this.settingsIcon($r('app.media.native_new_chat'))
        Text(this.label('上滑创建新会话', 'Pull up for new chat'))
          .layoutWeight(1).fontSize(this.appFontSize(15)).fontColor($r('app.color.native_chat_primary'))
        Toggle({ type: ToggleType.Switch, isOn: this.settings.pullUpNewChat })
          .selectedColor($r('app.color.native_chat_blue'))
          .accessibilityText(this.label('上滑创建新会话', 'Pull up for new chat'))
          .onChange((isOn: boolean) => {
            if (this.settings.pullUpNewChat === isOn) return;
            this.settings.pullUpNewChat = isOn;
            if (!isOn) {
              this.clearPullUpHoldTimer();
              this.pullUpActive = false;
              this.pullUpReady = false;
              this.pullUpRawVp = 0;
            }
            void this.saveSettings();
          })
      }
      .width('100%').constraintSize({ minHeight: 50 }).padding({ left: 16, right: 16, top: 4, bottom: 4 })
      Divider().color($r('app.color.native_chat_stroke'))
      this.locationRows()
    }
    .width('100%').borderRadius(16).clip(true).backgroundColor($r('app.color.native_chat_surface'))
    this.settingsLabel(() => this.label('语音', 'Speech'))
    NativeSpeechSettings({
      locale: this.settings.locale, fontScale: this.appFontScale(), engine: this.settings.speechEngine, voice: this.settings.speechVoice,
      cloudRecognition: isCloudAsrAvailable(this.speechOptions()), cloudSynthesis: isCloudTtsAvailable(this.speechOptions()),
      onEngine: (engine: HarmonySpeechEngine): void => {
        this.stopVoice();
        this.settings.speechEngine = engine;
        void this.saveSettings();
      },
      onVoice: (voice: HarmonySpeechVoice): void => {
        this.settings.speechVoice = voice;
        void this.saveSettings();
      },
    })
    this.settingsLabel(() => this.label('关于', 'About'))
    Column() {
      Row({ space: 12 }) {
        this.settingsIcon($r('app.media.native_settings_info'))
        Text(this.label('当前版本', "Current version")).layoutWeight(1).fontSize(this.appFontSize(15)).fontColor($r('app.color.native_chat_primary'))
        Text(this.appVersion).fontSize(this.appFontSize(14)).fontColor($r('app.color.native_chat_secondary'))
      }
      .width('100%').constraintSize({ minHeight: 50 }).padding({ left: 16, right: 16, top: 4, bottom: 4 })
      Divider().color($r('app.color.native_chat_stroke'))
      this.settingsRow($r('app.media.native_settings_download'),
        () => this.checkingUpdate ? this.label('检查中...', 'Checking…') : this.label('检查更新', 'Check for updates'),
        () => '', () => { void this.checkUpdate(); }, () => !this.checkingUpdate)
      Divider().color($r('app.color.native_chat_stroke'))
      this.settingsRow($r('app.media.native_settings_document'), () => this.label('更新日志', 'Release notes'), () => '',
        () => { this.switchSettingsSection('notes'); void this.loadReleaseNotes(); })
      Divider().color($r('app.color.native_chat_stroke'))
      this.settingsRow($r('app.media.native_settings_info'),
        () => this.label('问题反馈与日志上报', 'Feedback & Diagnostics'), () => '', () => { this.switchSettingsSection('feedback'); })
      Divider().color($r('app.color.native_chat_stroke'))
      this.settingsRow($r('app.media.native_settings_document'), () => this.label('隐私政策', 'Privacy policy'), () => '', () => {
        void openNuwaPrivacyPolicy(this.host()).catch(() => {
          this.toast(this.label('无法打开隐私政策', 'Unable to open the privacy policy'));
        });
      })
      Divider().color($r('app.color.native_chat_stroke'))
      this.settingsRow($r('app.media.native_settings_document'), () => this.label('API 文档与帮助', 'API Docs & Help'), () => '',
        () => { void this.openLink(DEEPSEEK_DOCS_URL); })
    }
    .width('100%').borderRadius(16).clip(true).backgroundColor($r('app.color.native_chat_surface'))
    Button({ type: ButtonType.Normal }) {
      Row({ space: 12 }) {
        Image($r('app.media.native_settings_sign_out')).width(20).height(20)
          .colorFilter(nativeIconTint($r('app.color.native_chat_error')))
          .draggable(false).accessibilityLevel('no')
        Text(this.label('退出登录', 'Sign Out')).layoutWeight(1).textAlign(TextAlign.Start)
          .fontSize(this.appFontSize(15)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_error'))
      }
      .width('100%').constraintSize({ minHeight: 50 }).padding({ left: 16, right: 16, top: 8, bottom: 8 })
    }
    .width('100%').borderRadius(16).padding(0).backgroundColor($r('app.color.native_chat_surface'))
    .clickEffect(NATIVE_CARD_CLICK_EFFECT)
    .enabled(!this.signingOut).onClick(() => {
      triggerNativeHaptic('warning');
      this.confirmSignOutAll();
    })
    Column({ space: 4 }) {
      Text('粤ICP备2026010599号-2A')
        .fontSize(this.appFontSize(12))
        .fontColor($r('app.color.native_chat_secondary'))
        .onClick(() => {
          void this.openLink('https://beian.miit.gov.cn/');
        })
      Text(this.label('内容由 AI 生成，请仔细甄别，并合法使用',
        'AI-generated content. Please verify carefully and use lawfully.'))
        .fontSize(this.appFontSize(12))
        .fontColor($r('app.color.native_chat_secondary'))
        .opacity(0.85)
        .textAlign(TextAlign.Center)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .padding({ top: 14, bottom: 6, left: 12, right: 12 })
  }

  @Builder
  private rankChordAccountCard() {
    Row({ space: 12 }) {
      Column({ space: 4 }) {
        Row({ space: 6 }) {
          if (this.isRankChordSignedIn()) {
            Image(this.rankChordAvatarSource())
              .alt($r('app.media.native_welcome_logo'))
              .width(22).height(22).borderRadius(11).objectFit(ImageFit.Cover).draggable(false)
          }
          Text(this.isRankChordSignedIn()
            ? (rankChordDisplayName(this.rcSession?.user) || this.label('RankChord 账号', 'RankChord Account'))
            : this.label('RankChord 账号', 'RankChord Account'))
            .fontSize(this.appFontSize(14)).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.native_chat_primary')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (!this.shouldShowRankAIGiftUi()) {
            Text(this.label('限时', 'Limited'))
              .fontSize(this.appFontSize(11)).fontWeight(FontWeight.Medium)
              .fontColor('#D97706').backgroundColor('#24F59E0B')
              .padding({ left: 6, right: 6, top: 2, bottom: 2 }).borderRadius(100)
          }
        }
        .alignItems(VerticalAlign.Center)
        if (this.isRankChordSignedIn()) {
          Text(this.isUsingRankAIFree()
            ? this.label(
              `当前生效：${this.rcSession?.user.primaryEmail || rankChordDisplayName(this.rcSession?.user)}`,
              `Active: ${this.rcSession?.user.primaryEmail || rankChordDisplayName(this.rcSession?.user)}`
            )
            : this.label('已登录（当前使用其他凭据）', 'Signed in (using another credential)'))
            .fontSize(this.appFontSize(12)).fontColor($r('app.color.native_chat_secondary'))
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.shouldShowRankAIGiftUi() && this.isUsingRankAIFree() &&
            this.balance?.grantedBalance !== undefined && this.balance?.toppedUpBalance !== undefined) {
            Text(this.label(
              `赠金 ¥${this.balance.grantedBalance} · 充值 ¥${this.balance.toppedUpBalance}`,
              `Gift ¥${this.balance.grantedBalance} · Top-up ¥${this.balance.toppedUpBalance}`
            ))
              .fontSize(this.appFontSize(12)).fontColor($r('app.color.native_chat_secondary'))
          }
          if (this.soonestExpiringGiftHint().length > 0) {
            Text(this.soonestExpiringGiftHint())
              .fontSize(this.appFontSize(11)).fontColor('#D97706')
          }
        } else {
          Text(this.label('登录或注册 RankChord 账号即可免费使用', 'Sign in or register a RankChord Account for free access'))
            .fontSize(this.appFontSize(12)).fontColor($r('app.color.native_chat_secondary'))
        }
      }
      .layoutWeight(1).alignItems(HorizontalAlign.Start)

      if (this.isRankChordSignedIn()) {
        Row({ space: 6 }) {
          if (!this.isUsingRankAIFree()) {
            Button(this.label('切换使用', 'Switch'), { buttonStyle: ButtonStyleMode.TEXTUAL })
              .height(34).fontSize(this.appFontSize(13)).fontColor($r('app.color.native_chat_blue_text'))
              .clickEffect(NATIVE_PILL_CLICK_EFFECT)
              .enabled(!this.settingsVerifying && !this.backupBusy)
              .onClick(() => {
                triggerNativeHaptic('light');
                void this.enableRankAIFree();
              })
          } else {
            Button(this.label('编辑资料', 'Edit Profile'), { buttonStyle: ButtonStyleMode.TEXTUAL })
              .height(34).fontSize(this.appFontSize(13)).fontColor($r('app.color.native_chat_primary'))
              .clickEffect(NATIVE_PILL_CLICK_EFFECT)
              .onClick(() => {
                triggerNativeHaptic('light');
                this.openRankChordProfileEditor();
              })
          }
          Button(this.label('退出登录', 'Sign Out'), { buttonStyle: ButtonStyleMode.TEXTUAL })
            .height(34).fontSize(this.appFontSize(13)).fontColor($r('app.color.native_chat_error'))
            .clickEffect(NATIVE_PILL_CLICK_EFFECT)
            .enabled(!this.settingsVerifying && !this.backupBusy)
            .onClick(() => {
              triggerNativeHaptic('light');
              void this.logoutRankChord();
            })
        }
      } else {
        Button(this.label('登录 / 注册', 'Sign In'), { type: ButtonType.Capsule })
          .height(34).padding({ left: 14, right: 14 }).fontSize(this.appFontSize(13)).fontWeight(FontWeight.Medium)
          .backgroundColor($r('app.color.native_chat_blue')).fontColor(Color.White)
          .clickEffect(NATIVE_PILL_CLICK_EFFECT)
          .enabled(!this.settingsVerifying && !this.backupBusy)
          .onClick(() => {
            triggerNativeHaptic('light');
            this.rcLoginVisible = true;
          })
      }
    }
    .width('100%').padding(14).borderRadius(16).alignItems(VerticalAlign.Center)
    .backgroundColor($r('app.color.native_chat_surface'))
  }

  @Builder
  private accountSettings() {
    this.rankChordAccountCard()
    if (!this.account && !this.compact()) {
      Row({ space: 12 }) {
        Column({ space: 4 }) {
          Text(this.label('DeepSeek API 账号', 'DeepSeek API Account')).fontSize(this.appFontSize(14))
            .fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
          Text(this.label('通过 DeepSeek 开放平台授权登录，免手动复制 API Key',
            'Authorize via DeepSeek Platform without pasting an API Key'))
            .fontSize(this.appFontSize(12)).fontColor($r('app.color.native_chat_secondary'))
        }
        .layoutWeight(1).alignItems(HorizontalAlign.Start)
        Button(this.label('账号登录', 'Sign In'), { type: ButtonType.Capsule })
          .height(34).padding({ left: 14, right: 14 }).fontSize(this.appFontSize(13)).fontWeight(FontWeight.Medium)
          .backgroundColor($r('app.color.native_chat_blue')).fontColor(Color.White)
          .clickEffect(NATIVE_PILL_CLICK_EFFECT)
          .enabled(!this.authorizing && !this.settingsVerifying && !this.backupBusy)
          .onClick(() => {
            triggerNativeHaptic('light');
            void this.startAuthorization();
          })
      }
      .width('100%').padding(14).borderRadius(16).alignItems(VerticalAlign.Center)
      .backgroundColor($r('app.color.native_chat_surface'))
    } else {
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween, alignItems: ItemAlign.Center,
        space: { main: LengthMetrics.vp(10), cross: LengthMetrics.vp(10) } }) {
        Column({ space: 6 }) {
          Row({ space: 6 }) {
            if (this.account) {
              Image($r('app.media.native_deepseek_logo'))
                .width(22).height(22).borderRadius(11).objectFit(ImageFit.Cover)
                .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
                .draggable(false).accessibilityLevel('no')
            }
            Text(this.label('DeepSeek API 账号', 'DeepSeek API Account')).fontSize(this.appFontSize(14))
              .fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
          }
          .alignItems(VerticalAlign.Center)
          if (this.account) {
            Text(this.accountToken() ? this.label(`当前生效：${this.account.label}`, `Active: ${this.account.label}`) :
              (this.isUsingRankAIFree() ?
                this.label('已登录（当前使用 RankChord 账号）',
                  'Signed in (using RankChord Account)') :
                this.label('已登录（当前使用自定义 API Key）',
                  'Signed in (using custom API Key)')))
              .fontSize(this.appFontSize(12)).fontColor($r('app.color.native_chat_secondary'))
          } else {
            Text(this.label('通过 DeepSeek 开放平台授权登录，免手动复制 API Key',
              'Authorize via DeepSeek Platform without pasting an API Key'))
              .fontSize(this.appFontSize(12)).fontColor($r('app.color.native_chat_secondary'))
          }
        }
        .constraintSize({ maxWidth: this.compact() ? '100%' : '70%' }).alignItems(HorizontalAlign.Start)
        Row({ space: 6 }) {
          if (this.account) {
            if (!this.accountToken()) {
              Button(this.label('切换使用', 'Switch'), { buttonStyle: ButtonStyleMode.TEXTUAL })
                .height(34).fontSize(this.appFontSize(13)).fontColor($r('app.color.native_chat_blue_text'))
                .clickEffect(NATIVE_PILL_CLICK_EFFECT)
                .enabled(!this.settingsVerifying).onClick(() => { void this.enableAccount(); })
            }
            Button(this.label('退出登录', 'Sign Out'), { buttonStyle: ButtonStyleMode.TEXTUAL })
              .height(34).fontSize(this.appFontSize(13)).fontColor($r('app.color.native_chat_error'))
              .clickEffect(NATIVE_PILL_CLICK_EFFECT)
              .enabled(!this.settingsVerifying).onClick(() => { void this.logoutAccount(); })
          } else {
            Button(this.label('账号登录', 'Sign In'), { type: ButtonType.Capsule })
              .height(34).fontSize(this.appFontSize(13)).backgroundColor($r('app.color.native_chat_blue'))
              .clickEffect(NATIVE_PILL_CLICK_EFFECT)
              .enabled(!this.authorizing && !this.settingsVerifying && !this.backupBusy)
              .onClick(() => { void this.startAuthorization(); })
          }
        }
      }
      .width('100%').padding(14).borderRadius(16).backgroundColor($r('app.color.native_chat_surface'))
    }
    Column({ space: 8 }) {
      Text(this.label('快捷服务商预设', 'Quick Provider Presets'))
        .width('100%').fontSize(this.appFontSize(13)).fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.native_chat_secondary'))
      Scroll() {
        Row({ space: 8 }) {
          ForEach(NATIVE_PROVIDER_PRESETS, (preset: NativeProviderPreset) => {
            Button(this.settings.locale === 'en-US' ? preset.nameEn : preset.nameZh, { type: ButtonType.Capsule })
              .height(32).padding({ left: 12, right: 12 }).fontSize(this.appFontSize(12.5))
              .fontColor(this.settingsProtocol === preset.protocol && this.settingsBase.trim() === preset.baseUrl
                ? $r('app.color.native_chat_blue_text') : $r('app.color.native_chat_primary'))
              .backgroundColor(this.settingsProtocol === preset.protocol && this.settingsBase.trim() === preset.baseUrl
                ? $r('app.color.native_chat_selected') : $r('app.color.native_chat_field'))
              .border({
                width: 0.75,
                color: this.settingsProtocol === preset.protocol && this.settingsBase.trim() === preset.baseUrl
                  ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_stroke'),
              })
              .clickEffect(NATIVE_PILL_CLICK_EFFECT)
              .enabled(!this.settingsVerifying)
              .onClick(() => {
                triggerNativeHaptic('selection');
                this.settingsProtocol = preset.protocol;
                this.settingsBase = preset.baseUrl;
                this.settingsModel = preset.defaultModel;
                this.settingsError = '';
                this.commitSettingsModel();
              })
          }, (preset: NativeProviderPreset): string => preset.id)
        }
      }
      .scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off).width('100%')
    }
    .width('100%').padding(14).borderRadius(16).backgroundColor($r('app.color.native_chat_surface'))
    Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween, alignItems: ItemAlign.Center,
      space: { main: LengthMetrics.vp(10), cross: LengthMetrics.vp(8) } }) {
      Text(this.label('接口协议', 'API Protocol')).fontSize(this.appFontSize(14)).fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.native_chat_primary'))
      Select([
        { value: this.label('OpenAI 兼容', 'OpenAI Compatible') },
        { value: this.label('Anthropic 兼容', 'Anthropic Compatible') },
        { value: 'Google Gemini' },
      ])
        .font({ size: this.appFontSize(14) })
        .optionFont({ size: this.appFontSize(14) })
        .selectedOptionFont({ size: this.appFontSize(14) })
        .selected(this.settingsProtocol === 'anthropic' ? 1 : (this.settingsProtocol === 'gemini' ? 2 : 0))
        .value(this.settingsProtocol === 'anthropic' ? this.label('Anthropic 兼容', 'Anthropic Compatible') :
          (this.settingsProtocol === 'gemini' ? 'Google Gemini' : this.label('OpenAI 兼容', 'OpenAI Compatible')))
        .enabled(!this.settingsVerifying)
        .onSelect((index: number) => {
          const next: NativeApiProtocol = index === 1 ? 'anthropic' : (index === 2 ? 'gemini' : 'openai');
          this.settingsProtocol = next;
          const base = this.settingsBase.trim().toLowerCase();
          const model = this.settingsModel.trim();
          const isKnownDefaultBase = !base || base === 'https://api.deepseek.com' ||
            base === 'https://api.deepseek.com/v1' || base === 'https://api.deepseek.com/anthropic' ||
            base === 'https://generativelanguage.googleapis.com' || base === 'https://api.openai.com/v1';
          if (next === 'gemini') {
            if (isKnownDefaultBase) {
              this.settingsBase = DEFAULT_GEMINI_BASE_URL;
            }
            if (!model || model === 'deepseek-chat' || model === 'deepseek-flash') {
              this.settingsModel = DEFAULT_GEMINI_MODEL;
            }
          } else {
            if (base === 'https://generativelanguage.googleapis.com') {
              this.settingsBase = 'https://api.deepseek.com';
            }
            if (next === 'anthropic' && isKnownDefaultBase &&
              (!model || model === 'deepseek-chat' || model.startsWith('gemini-'))) {
              this.settingsModel = 'deepseek-flash';
            } else if (next === 'openai' && isKnownDefaultBase &&
              (!model || model === 'deepseek-flash' || model.startsWith('gemini-'))) {
              this.settingsModel = 'deepseek-chat';
            }
          }
          this.settingsError = '';
          this.commitSettingsModel();
        })
    }
    .width('100%').padding(14).borderRadius(16).backgroundColor($r('app.color.native_chat_surface'))
    if (this.settings.credentialDraft || !this.settingsEndpointMatches()) {
      Text(this.label('当前对话仍使用已保存的接口；验证成功后才会切换。',
        'Current chats keep using the saved endpoint until verification succeeds.'))
        .width('100%').fontSize(this.appFontSize(12)).fontColor($r('app.color.native_chat_caption'))
        .padding({ left: 14, right: 14, top: 2, bottom: 4 })
    }
    this.credentialField(() => this.label('API 地址 (Base URL)', 'API Base URL'), () => this.settingsBase,
      () => this.settingsProtocol === 'gemini'
        ? this.label('例如 https://generativelanguage.googleapis.com 或自定义反代地址',
          'e.g. https://generativelanguage.googleapis.com or custom proxy')
        : this.label('例如 https://api.deepseek.com 或 https://api.openai.com/v1',
          'e.g. https://api.deepseek.com or https://api.openai.com/v1'),
      InputType.URL, (value: string) => { this.settingsBase = value; this.settingsError = ''; })
    this.credentialField(() => this.label('模型名称', 'Model Name'), () => this.settingsModel,
      () => this.settingsProtocol === 'gemini'
        ? this.label('例如 gemini-flash-latest、gemini-pro-latest', 'e.g. gemini-flash-latest, gemini-pro-latest')
        : this.label('例如 deepseek-chat、deepseek-reasoner、gpt-4o', 'e.g. deepseek-chat, deepseek-reasoner, gpt-4o'),
      InputType.Normal, (value: string) => { this.settingsModel = value; this.settingsError = ''; })
    this.apiKeySettings()
    if (!this.wide() && this.canVerifySettings()) {
      Button(this.settingsVerifying ? this.label('正在验证...', 'Verifying...') : this.label('确定', 'Confirm'),
        { type: ButtonType.Capsule })
        .width('100%').height(44).margin({ top: 4 }).fontSize(this.appFontSize(15)).fontWeight(FontWeight.Medium)
        .backgroundColor($r('app.color.native_chat_blue')).fontColor(Color.White)
        .clickEffect(NATIVE_PILL_CLICK_EFFECT)
        .enabled(!this.settingsVerifying)
        .onClick(() => {
          triggerNativeHaptic('light');
          void this.verifySettingsKey();
        })
    }
    Text(this.label(
      '聊天记录仅保存在当前设备本地，换机或跨设备请前往「数据管理」导出并导入记录包。',
      'Chat history is stored locally on this device. To move chats to another device, use Export / Import in Data Management.'))
      .width('100%').fontSize(this.appFontSize(12)).lineHeight(this.appFontSize(18))
      .fontColor($r('app.color.native_chat_caption')).padding({ left: 6, right: 6, top: 4 })
  }

  @Builder
  private credentialField(title: () => string, value: () => string, placeholder: () => string, input: InputType,
    change: (text: string) => void) {
    Column({ space: 8 }) {
      Text(title()).width('100%').fontSize(this.appFontSize(14)).fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.native_chat_primary'))
      TextInput({ text: value(), placeholder: placeholder() }).type(input).width('100%').height(42)
        .fontSize(this.appFontSize(14))
        .backgroundColor($r('app.color.native_chat_field')).fontColor($r('app.color.native_chat_primary'))
        .placeholderColor($r('app.color.native_chat_caption')).enabled(!this.settingsVerifying)
        .onChange(change).onBlur(() => { this.commitSettingsModel(); })
        .enterKeyType(EnterKeyType.Done).onSubmit(() => { this.commitSettingsModel(); })
    }
    .width('100%').alignItems(HorizontalAlign.Start).padding(14).borderRadius(16)
    .backgroundColor($r('app.color.native_chat_surface'))
  }

  @Builder
  private apiKeySettings() {
    Column({ space: 8 }) {
      Text(this.label('输入 API Key 开始使用', 'Enter an API Key to get started'))
        .width('100%').fontSize(this.appFontSize(14)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
      if (this.settings.apiKey && !this.settingsKeyEditing && this.settingsEndpointMatches()) {
        Row({ space: 8 }) {
          Text('*'.repeat(this.settings.apiKey.length)).layoutWeight(1).fontSize(this.appFontSize(14)).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis }).fontColor($r('app.color.native_chat_secondary'))
          if (this.settings.authMode !== 'api-key') {
            Button(this.label('切换为此 Key', 'Use Key'), { buttonStyle: ButtonStyleMode.TEXTUAL })
              .height(32).fontSize(this.appFontSize(12)).fontColor($r('app.color.native_chat_blue_text'))
              .clickEffect(NATIVE_PILL_CLICK_EFFECT)
              .enabled(!this.settingsVerifying)
              .onClick(() => { void this.enableApiKeyMode(); })
          }
          this.iconButton($r('app.media.native_edit'), this.label('修改 API Key', 'Edit API Key'),
            () => { this.editSettingsKey(); }, 32, 16, $r('app.color.native_chat_blue_text'))
        }
        .width('100%').height(42).padding({ left: 12, right: 4 }).borderRadius(21)
        .backgroundColor($r('app.color.native_chat_field'))
      } else {
        Row({ space: 4 }) {
          TextInput({ text: this.settingsKey, placeholder: allowsKeylessNativeApi(this.settingsBase, this.settingsProtocol) ?
            this.label('局域网服务可留空', 'Optional for local services') : this.label('请输入 API Key', 'Enter API Key') })
            .id('nuwa-account-api-key').defaultFocus(this.wide()).layoutWeight(1).height(42)
            .fontSize(this.appFontSize(14))
            .type(this.showSettingsKeyPlain ? InputType.Normal : InputType.Password)
            .showPasswordIcon(false).enterKeyType(EnterKeyType.Done)
            .backgroundColor(Color.Transparent).fontColor($r('app.color.native_chat_primary'))
            .placeholderColor($r('app.color.native_chat_caption')).enabled(!this.settingsVerifying)
            .onChange((value: string) => { this.settingsKey = value; this.settingsError = ''; })
            .onBlur(() => { this.finishSettingsKeyEdit(); })
            .onSubmit(() => { void this.verifySettingsKey(); })
          if (this.settingsKey.length > 0) {
            this.symbolIconButton(
              this.showSettingsKeyPlain ? $r('sys.symbol.eye_slash') : $r('sys.symbol.eye'),
              this.showSettingsKeyPlain ? this.label('隐藏密钥', 'Hide key') : this.label('显示密钥', 'Show key'),
              () => {
                triggerNativeHaptic('selection');
                this.showSettingsKeyPlain = !this.showSettingsKeyPlain;
              },
              32, 16, $r('app.color.native_chat_secondary')
            )
          }
          if (this.wide() && this.canVerifySettings()) {
            Button(this.settingsVerifying ? this.label('正在验证...', 'Verifying...') : this.label('确定', 'Confirm'),
              { buttonStyle: ButtonStyleMode.TEXTUAL })
              .height(34).fontSize(this.appFontSize(13)).fontColor($r('app.color.native_chat_blue_text'))
              .enabled(!this.settingsVerifying).onClick(() => { void this.verifySettingsKey(); })
          }
        }
        .width('100%').height(42).borderRadius(21).backgroundColor($r('app.color.native_chat_field'))
        if (this.settingsError) {
          Text(this.settingsError).width('100%').fontSize(this.appFontSize(13)).fontColor($r('app.color.native_chat_error'))
        }
      }
    }
    .width('100%').alignItems(HorizontalAlign.Start).padding(14).borderRadius(16)
    .backgroundColor($r('app.color.native_chat_surface'))
  }

  private settingsHeaderHeight(): number {
    return this.wide() ? 60 : this.compact() ? 54 : 66;
  }

  @Builder
  private settingsHeader() {
    Column() {
      if (!this.wide()) {
        Row().width(38).height(4).borderRadius(2).margin({ top: 8, bottom: 2 }).backgroundColor('#5980808A')
      }
      Stack({ alignContent: Alignment.Center }) {
        Row() {
          if (this.settingsSection === 'root') {
            Blank().width(this.compact() ? 30 : 38)
          } else {
            Row() {
              this.iconButton($r('app.media.native_chevron_left'), this.label('返回', "Back"),
                () => { this.returnToSettings(); }, this.compact() ? 30 : 38, 18,
                $r('app.color.native_chat_primary'), Color.Transparent)
            }
            .borderRadius(999).attributeModifier(this.headerCapsuleModifier)
          }
          Blank().layoutWeight(1)
          Row() {
            this.iconButton($r('app.media.native_close'), this.label('关闭', "Close"),
              () => { this.closeSettings(); }, this.compact() ? 30 : 38, 16,
              $r('app.color.native_chat_primary'), Color.Transparent)
          }
          .borderRadius(999).attributeModifier(this.headerCapsuleModifier)
        }
        .width('100%')
        Row() {
          Text(this.settingsTitle()).textAlign(TextAlign.Center)
            .fontSize(this.appFontSize(this.compact() ? 14 : 16)).lineHeight(this.compact() ? 18 : 22).fontWeight(600)
            .fontColor($r('app.color.native_chat_primary'))
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            .constraintSize({ maxWidth: this.compact() ? 140 : 200 })
        }
        .height(this.compact() ? 30 : 38).padding({ left: 16, right: 16 }).borderRadius(999)
        .attributeModifier(this.headerCapsuleModifier)
      }
      .width('100%').padding({
        left: this.compact() ? 10 : 16, right: this.compact() ? 10 : 16,
        top: this.wide() ? 12 : 4, bottom: this.compact() ? 4 : 8,
      })
    }
    .width('100%').enabled(!this.signingOut)
    .linearGradient({
      direction: GradientDirection.Bottom,
      colors: [
        [$r('app.color.native_chat_sidebar'), 0.0],
        [$r('app.color.native_chat_sidebar_clear'), 0.42],
      ],
    })
    .onTouch((event: TouchEvent) => { this.trackSettingsTouch(event, true); })
    .parallelGesture(
      PanGesture({ direction: PanDirection.Down, distance: 3 })
        .onActionStart((event: GestureEvent) => { this.startSettingsDrag(event, true); })
        .onActionUpdate((event: GestureEvent) => { this.updateSettingsDrag(event); })
        .onActionEnd((event: GestureEvent) => { this.finishSettingsDrag(event); })
        .onActionCancel(() => { this.finishSettingsDrag(); })
    )
  }

  @Builder
  private settingsPage() {
    Navigation(this.settingsNavStack) {
      Scroll(this.settingsScroll) {
        Column({ space: 10 }) {
          Blank().height(this.settingsHeaderHeight())
          if (this.settingsSection === 'account') {
            this.accountSettings()
          } else if (this.settingsSection === 'balance') {
            NativeRankAIBalanceView({
              locale: this.settings.locale,
              compact: this.compact(),
              fontScale: this.appFontScale(),
              session: this.rcSession,
              onSessionUpdated: (next: NativeRankChordSession): void => {
                this.rcSession = next;
              },
              onRefreshBalance: (): void => {
                void this.refreshBalance(true);
              },
              onOpenLink: (url: string): void => {
                void this.openLink(url);
              },
              onToast: (message: string): void => {
                this.toast(message);
              },
            })
          } else if (this.settingsSection === 'data') {
            NativeDataSettings({
              busy: this.backupBusy, sessionCount: this.history.sessions.length, locale: this.settings.locale,
              fontScale: this.appFontScale(),
              historyImportProgress: this.historyImportProgress, historyImportResult: this.historyImportResult,
              historyImportFailed: this.historyImportFailed,
              autoCompactEnabled: this.settings.autoCompactEnabled,
              activeCompactionCount: this.totalActiveCompactionCount(),
              onMigration: () => { this.chooseHistoryMigration(); },
              onShareImport: () => { this.openShareImport(); },
              onImport: () => { void this.importChatHistory(); },
              onExport: () => { void this.exportChatHistory(); },
              onExportStudio: () => { void this.exportStudioBackup(); },
              onDeleteAll: () => { this.deleteSessions([], 'all'); },
              onToggleAutoCompact: (enabled: boolean): void => {
                this.settings.autoCompactEnabled = enabled;
                void this.saveSettings();
              },
              onDisableAllCompactions: (): void => {
                void this.disableAllCompactionsGlobally();
              },
            })
          } else if (this.settingsSection === 'notes') {
            this.releaseNotesPage()
          } else if (this.settingsSection === 'feedback') {
            NativeFeedbackReport({
              locale: this.settings.locale, appVersion: this.appVersion, apiProtocol: this.settings.protocol,
              fontScale: this.appFontScale(),
              authMode: this.settings.authMode, viewportWidth: this.viewportWidth, viewportHeight: this.viewportHeight,
            })
          } else {
            this.settingsRoot()
          }
        }
        .width('100%').padding({
          left: this.compact() ? 10 : 16, right: this.compact() ? 10 : 16,
          top: 4, bottom: this.compact() ? 20 : 36,
        }).alignItems(HorizontalAlign.Start)
      }
      .width('100%').height('100%').scrollBar(BarState.Off)
      .nestedScroll({ scrollForward: NestedScrollMode.SELF_ONLY, scrollBackward: NestedScrollMode.SELF_ONLY })
      .onDidScroll((_xOffset: number, yOffset: number) => {
        if (Math.abs(yOffset) > 0.5) {
          this.settingsInnerScrolled = true;
          this.settingsDragStartedAt = 0;
        }
      })
      .enabled(!this.signingOut)
      .onTouch((event: TouchEvent) => { this.trackSettingsTouch(event, false); })
      .parallelGesture(
        PanGesture({ direction: PanDirection.Down, distance: 5 })
          .onActionStart((event: GestureEvent) => { this.startSettingsDrag(event, false); })
          .onActionUpdate((event: GestureEvent) => { this.updateSettingsDrag(event); })
          .onActionEnd((event: GestureEvent) => { this.finishSettingsDrag(event); })
          .onActionCancel(() => { this.finishSettingsDrag(); })
      )
    }
    .mode(NavigationMode.Stack)
    .titleMode(NavigationTitleMode.Mini)
    .hideBackButton(true)
    .hideToolBar(true)
    .title({
      builder: (): void => { this.settingsHeader(); },
      height: this.settingsHeaderHeight(),
    }, {
      backgroundColor: Color.Transparent,
      barStyle: BarStyle.STACK,
    })
    .width('100%').height('100%').backgroundColor(Color.Transparent)
    .translate({ y: this.wide() ? 0 : this.settingsDragOffset })
  }

  @Builder
  private authorizationPage() {
    Column() {
      Row({ space: 8 }) {
        if (this.authorizationInBrowser) {
          Blank().layoutWeight(1)
        } else {
          Text(this.authorizationStatus).fontSize(this.appFontSize(13)).fontColor($r('app.color.native_chat_secondary')).layoutWeight(1)
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        if (this.authorizationUrl && !this.authorizationInBrowser) {
          Button(this.label('使用浏览器', 'Use browser'), { buttonStyle: ButtonStyleMode.TEXTUAL })
            .fontSize(this.appFontSize(14))
            .enabled(!this.storingAccount).onClick(() => { this.switchAuthorizationToBrowser(); })
        }
        Button(this.label('关闭', "Close"), { buttonStyle: ButtonStyleMode.TEXTUAL })
          .fontSize(this.appFontSize(14)).enabled(!this.storingAccount)
          .onClick(() => { this.cancelAuthorization(); })
      }
      .width('100%').padding({ left: 14, right: 8, top: 6, bottom: 6 })
      if (this.authorizationUrl) {
        ForEach([this.authAttempt], (attempt: number) => {
          Web({ src: this.authorizationUrl, controller: this.authBrowser }).width('100%').layoutWeight(1)
            .mixedMode(MixedMode.None).javaScriptAccess(true).domStorageAccess(true).fileAccess(false)
            .onLoadIntercept((event) => {
              return attempt !== this.authAttempt ||
                this.interceptAuthorization(event.data.getRequestUrl(), event.data.isMainFrame());
            })
        }, (attempt: number): string => attempt.toString())
      } else if (this.authorizationRetry) {
        Column({ space: 12 }) {
          if (this.authorizationInBrowser) {
            Text(this.authorizationStatus).fontSize(this.appFontSize(15)).fontColor($r('app.color.native_chat_secondary'))
              .textAlign(TextAlign.Center)
          }
          Button(this.label('重试', 'Try again'), { buttonStyle: ButtonStyleMode.TEXTUAL })
            .fontSize(this.appFontSize(14))
            .onClick(() => { void this.loadAuthorization(this.authorizationInBrowser); })
        }
        .width('100%').layoutWeight(1).justifyContent(FlexAlign.Center).padding(24)
      } else if (!this.authorizationInBrowser) {
        Column() { LoadingProgress().width(30).height(30) }
        .width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
      } else {
        Column() {
          Text(this.authorizationStatus).fontSize(this.appFontSize(15)).fontColor($r('app.color.native_chat_secondary'))
            .textAlign(TextAlign.Center)
        }
        .width('100%').layoutWeight(1).justifyContent(FlexAlign.Center).padding(24)
      }
    }
    .width('100%').height('100%').backgroundColor($r('app.color.native_chat_bg'))
  }

  private sidebarSessionTitle(title: string): string {
    return title || this.label('新对话', 'New chat');
  }

  private beginSidebarSelection(id: string): void {
    if (this.selecting || this.backupBusy || !this.session(id)) return;
    this.finishSidebarRename(this.renamingId, this.renameText);
    this.selectedIds = [id];
    this.selecting = true;
  }

  private async editSidebarConversation(id: string, edit: () => void): Promise<void> {
    if (!this.canEditSidebarMetadata(id)) return;
    this.sidebarMetadataLoads++;
    try {
      if (this.session(id)?.unloaded) await this.retryConversation(id);
      if (this.canEditSidebarMetadata(id) && !this.session(id)?.unloaded) edit();
    } finally {
      this.sidebarMetadataLoads--;
      this.trimConversationCache();
    }
  }

  private beginSidebarRename(session: NativeSidebarSession): Promise<void> {
    return this.editSidebarConversation(session.id, (): void => {
      if (this.selecting || this.renamingId === session.id ||
        (!this.drawerOpen && (!this.wide() || this.settings.desktopSidebarCollapsed))) return;
      this.finishSidebarRename(this.renamingId, this.renameText);
      this.renameText = this.sidebarSessionTitle(this.session(session.id)?.title ?? session.title);
      this.renamingId = session.id;
    });
  }

  private focusSidebarRename(id: string, retry: boolean = true): void {
    setTimeout((): void => {
      if (this.renamingId !== id) return;
      try {
        this.getUIContext().getFocusController().requestFocus('nuwa-sidebar-rename-' + id);
      } catch {
        // An open system menu can own focus until its close animation finishes.
        if (retry) this.focusSidebarRename(id, false);
      }
    }, retry ? 0 : 160);
  }

  private cancelSidebarRename(id: string): void {
    if (!id || this.renamingId !== id) return;
    this.renamingId = '';
    this.renameText = '';
    this.updateSidebarRows();
  }

  private finishSidebarRename(id: string, title: string): void {
    if (!id || this.renamingId !== id) return;
    this.cancelSidebarRename(id);
    const current = this.session(id);
    const trimmed = title.trim();
    if (!this.canModifyHistory() || !current || current.unloaded || current.unreadable || !trimmed ||
      trimmed === this.sidebarSessionTitle(current.title)) {
      this.trimConversationCache();
      return;
    }
    this.history = renameConversation(this.history, id, trimmed);
    void this.save();
  }

  private handleSidebarRenameKey(id: string, event: KeyEvent): boolean {
    if (event.type !== KeyType.Down || event.keyCode !== KeyCode.KEYCODE_ESCAPE) return false;
    this.cancelSidebarRename(id);
    this.trimConversationCache();
    return true;
  }

  private canModifyHistory(): boolean {
    return this.loaded && !this.backupBusy && !this.migrationInProgress && !this.signingOut;
  }

  private canEditSidebarMetadata(id: string): boolean {
    const session = this.session(id);
    return this.canModifyHistory() && !!session && !session.unreadable;
  }

  private canPinSidebarSelection(): boolean {
    return this.selectedIds.length > 0 && this.selectedIds.every((id: string): boolean => this.canEditSidebarMetadata(id));
  }

  private pinSidebarSession(id: string): Promise<void> {
    return this.editSidebarConversation(id, (): void => {
      this.history = toggleConversationPin(this.history, id);
      void this.save();
    });
  }

  private branchSidebarSession(id: string): Promise<void> {
    return this.editSidebarConversation(id, (): void => {
      const source = this.session(id);
      if (!source || source.unloaded || source.unreadable) return;
      const existingTitles = new Set<string>();
      for (const item of this.history.sessions) {
        existingTitles.add(item.title);
      }
      const branched = branchConversation(
        source,
        existingTitles,
        this.label('新对话', 'New chat'),
        this.label('分支', 'Branch')
      );
      this.rememberCurrentDraft();
      this.stopVoice();
      this.history = upsertConversation(this.history, branched, true);
      this.restoreDraft(branched.id);
      this.closeMessageEditor();
      this.titleTap = 0;
      this.status = '';
      this.scrollToLatest();
      void this.save();
      this.setDrawer(false);
      this.syncContinuationState();
      this.toast(
        this.label(
          `已创建分支「${branched.title}」，原对话完整保留`,
          `Created branch "${branched.title}" — original chat kept intact`
        )
      );
    });
  }

  private async pinSidebarSelection(): Promise<void> {
    if (!this.canPinSidebarSelection()) return;
    const ids = this.selectedIds;
    for (const id of ids) {
      if (this.session(id)?.unloaded) await this.retryConversation(id);
      if (this.selectedIds !== ids || !this.canPinSidebarSelection() || this.session(id)?.unloaded) return;
    }
    this.history = setConversationsPinned(this.history, ids, !this.allPinned());
    this.resetSelection();
    void this.save();
  }

  private sidebarMenuAnchorInset(): number {
    const drawerWidth = this.wide() ? this.desktopSidebarWidth() : this.drawerWidth();
    const triggerLeft = drawerWidth - SIDEBAR_END_PADDING - SIDEBAR_ROW_END_PADDING - SIDEBAR_MENU_TRIGGER_SIZE;
    // Stay inside the native menu's window gutter so ArkUI can keep the requested alignment.
    return Math.ceil(Math.max(5, triggerLeft + SIDEBAR_MENU_WIDTH + SIDEBAR_MENU_EDGE_INSET - this.viewportWidth));
  }

  @Builder
  private sidebarMenuLabel(icon: Resource, title: string, color: ResourceColor = $r('app.color.native_chat_primary')) {
    Row({ space: 8 }) {
      Image(icon).width(16).height(16).colorFilter(nativeIconTint(color))
        .draggable(false).accessibilityLevel('no')
      Text(title).fontSize(this.appFontSize(14)).fontColor(color)
    }
    .height(40).padding({ left: 10, right: 10 })
  }

  @Builder
  private sidebarMenuSymbolLabel(symbol: Resource, title: string, color: ResourceColor = $r('app.color.native_chat_primary')) {
    Row({ space: 8 }) {
      SymbolGlyph(symbol).fontSize(16).fontWeight(FontWeight.Medium).fontColor([color])
        .renderingStrategy(SymbolRenderingStrategy.SINGLE)
        .accessibilityLevel('no')
      Text(title).fontSize(this.appFontSize(14)).fontColor(color)
    }
    .height(40).padding({ left: 10, right: 10 })
  }

  @Builder
  private sessionMenu(session: NativeSidebarSession) {
    Menu() {
      MenuItem(this.sidebarMenuLabel($r('app.media.native_pin'),
        session.pinnedAt ? this.label('取消置顶', "Unpin") : this.label('置顶', "Pin")))
        .enabled(this.canEditSidebarMetadata(session.id)).onClick(() => {
          triggerNativeHaptic('selection');
          void this.pinSidebarSession(session.id);
        })
      MenuItem(this.sidebarMenuLabel($r('app.media.native_copy'), this.label('创建分支', "Branch chat")))
        .enabled(this.canEditSidebarMetadata(session.id)).onClick(() => {
          triggerNativeHaptic('selection');
          void this.branchSidebarSession(session.id);
        })
      MenuItem(this.sidebarMenuSymbolLabel($r('sys.symbol.share'), this.label('分享对话', 'Share')))
        .enabled(!this.backupBusy).onClick(() => { void this.shareSessionById(session.id); })
      MenuItem(this.sidebarMenuLabel($r('app.media.native_select'), this.label('多选', "Select")))
        .onClick(() => { this.beginSidebarSelection(session.id); })
      MenuItem(this.sidebarMenuLabel($r('app.media.native_edit'), this.label('重命名', "Rename")))
        .enabled(this.canEditSidebarMetadata(session.id))
        .onClick(() => { void this.beginSidebarRename(session); })
      MenuItem(this.sidebarMenuLabel($r('app.media.native_trash'), this.label('删除', "Delete"),
        $r('app.color.native_chat_error')))
        .onClick(() => { this.deleteSessions([session.id], 'single'); })
    }
    .constraintSize({ minWidth: SIDEBAR_MENU_WIDTH })
  }

  @Builder
  private sidebarMenuTrigger(session: NativeSidebarSession, _inset: number) {
    Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.TEXTUAL }) {
      Text('⋯').fontSize(18).fontColor($r('app.color.native_chat_secondary'))
    }
    .width(SIDEBAR_MENU_TRIGGER_SIZE).height(SIDEBAR_MENU_TRIGGER_SIZE).padding(0)
    .clickEffect(NATIVE_ICON_CLICK_EFFECT)
    .accessibilityText(this.label('对话选项', "Chat options"))
    .bindMenu(this.sessionMenu(session), {
      placement: Placement.BottomRight,
      borderRadius: 14,
      targetSpace: LengthMetrics.vp(4),
    })
  }

  @Builder
  private drawerItem(session: NativeSidebarSession) {
    if (!this.selecting && this.renamingId === session.id) {
      TextInput({ text: this.renameText })
        .id('nuwa-sidebar-rename-' + session.id)
        .width('100%').height(this.wide() ? 40 : 44)
        .padding({ left: this.wide() ? 10 : 12, right: this.wide() ? 10 : 12 })
        .fontSize(this.appFontSize(this.wide() ? 14 : 16)).fontColor($r('app.color.native_chat_primary'))
        .borderRadius(this.wide() ? 12 : 16)
        .border({ width: 1, color: $r('app.color.native_chat_blue') })
        .backgroundColor($r('app.color.native_chat_field'))
        .accessibilityText(this.label('重命名对话', 'Rename chat'))
        .selectAll(true).enterKeyType(EnterKeyType.Done)
        .onAppear(() => { this.focusSidebarRename(session.id); })
        .onChange((title: string) => {
          if (this.renamingId === session.id) this.renameText = title;
        })
        .onSubmit((_key: EnterKeyType, event: SubmitEvent) => { this.finishSidebarRename(session.id, event.text); })
        .onBlur(() => { this.finishSidebarRename(session.id, this.renameText); })
        .onKeyPreIme((event: KeyEvent): boolean => this.handleSidebarRenameKey(session.id, event))
    } else {
      if (this.selecting) {
        Row() {
          Row() {
            Checkbox({ name: session.id }).select(this.selectedIds.includes(session.id))
              .shape(CheckBoxShape.CIRCLE).selectedColor($r('app.color.native_chat_blue'))
              .width(20).height(20).margin({ right: 10 })
              .hitTestBehavior(HitTestMode.None).accessibilityLevel('no')
            if (session.pinnedAt) {
              Image($r('app.media.native_pin')).width(13).height(13).margin({ right: 5 }).opacity(0.85)
                .colorFilter(nativeIconTint($r('app.color.native_chat_blue_text'))).draggable(false).accessibilityLevel('no')
            }
            Text(this.sidebarSessionTitle(session.title)).fontSize(this.appFontSize(this.wide() ? 14 : 16)).layoutWeight(1).maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .fontColor($r('app.color.native_chat_primary'))
          }
          .height('100%').layoutWeight(1).focusable(true)
          .onClick(() => {
            triggerNativeHaptic('selection');
            this.toggleSelected(session.id);
          })
        }
        .height(this.wide() ? 40 : 44).width('100%').padding({ left: this.wide() ? 10 : 12, right: SIDEBAR_ROW_END_PADDING })
        .borderRadius(this.wide() ? 12 : 16)
        .backgroundColor(Color.Transparent)
      } else {
        Row() {
          Row() {
            if (session.pinnedAt) {
              Image($r('app.media.native_pin')).width(13).height(13).margin({ right: 5 }).opacity(0.85)
                .colorFilter(nativeIconTint($r('app.color.native_chat_blue_text'))).draggable(false).accessibilityLevel('no')
            }
            Column({ space: 2 }) {
              if (session.searchHit && session.searchHit.isTitleHit && session.searchHit.highlightEnd > session.searchHit.highlightStart) {
                Text() {
                  Span(session.searchHit.snippet.slice(0, session.searchHit.highlightStart))
                  Span(session.searchHit.snippet.slice(session.searchHit.highlightStart, session.searchHit.highlightEnd))
                    .fontColor($r('app.color.native_chat_blue_text'))
                    .fontWeight(FontWeight.Medium)
                  Span(session.searchHit.snippet.slice(session.searchHit.highlightEnd))
                }
                .fontSize(this.appFontSize(this.wide() ? 14 : 16)).width('100%').maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .fontColor(session.id === this.history.activeId ?
                  $r('app.color.native_chat_blue_text') : $r('app.color.native_chat_primary'))
              } else {
                Text(this.sidebarSessionTitle(session.title)).fontSize(this.appFontSize(this.wide() ? 14 : 16)).width('100%').maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .fontColor(session.id === this.history.activeId ?
                    $r('app.color.native_chat_blue_text') : $r('app.color.native_chat_primary'))
              }
              if (session.searchHit && !session.searchHit.isTitleHit && session.searchHit.snippet.length > 0) {
                Text() {
                  Span(session.searchHit.snippet.slice(0, session.searchHit.highlightStart))
                  Span(session.searchHit.snippet.slice(session.searchHit.highlightStart, session.searchHit.highlightEnd))
                    .fontColor($r('app.color.native_chat_blue_text'))
                    .fontWeight(FontWeight.Medium)
                  Span(session.searchHit.snippet.slice(session.searchHit.highlightEnd))
                }
                .fontSize(this.appFontSize(12))
                .fontColor($r('app.color.native_chat_secondary'))
                .width('100%')
                .maxLines(2)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
          }
          .constraintSize({ minHeight: this.wide() ? 28 : 32 }).layoutWeight(1).focusable(true)
          .onClick(() => {
            triggerNativeHaptic('selection');
            const targetMsg = session.searchHit && !session.searchHit.isTitleHit ? (session.searchHit.messageId ?? '') : '';
            this.activate(session.id, targetMsg);
          })
          .bindContextMenu(this.sessionMenu(session), ResponseType.LongPress)
        }
        .constraintSize({ minHeight: this.wide() ? 40 : 44 }).width('100%')
        .padding({ left: this.wide() ? 10 : 12, right: SIDEBAR_ROW_END_PADDING, top: 6, bottom: 6 })
        .borderRadius(this.wide() ? 12 : 16)
        .backgroundColor(session.id === this.history.activeId ?
          $r('app.color.native_chat_active_session') : Color.Transparent)
      }
    }
  }

  private async exportSidebarSelection(): Promise<void> {
    if (this.selectedIds.length === 0 || this.backupBusy) return;
    const ids = this.selectedIds.slice();
    const res = await this.getUIContext().getPromptAction().showDialog({
      title: this.label(`导出已选 ${ids.length} 个对话`, `Export ${ids.length} Selected Chats`),
      message: this.label('请选择调用系统分享面板或保存 ZIP 归档到文件目录。', 'Share via system sheet or save ZIP archive to Files.'),
      buttons: [
        { text: this.label('取消', 'Cancel'), color: '#61666B' },
        { text: this.label('保存到文件', 'Save to Files'), color: '#2563EB' },
        { text: this.label('系统分享', 'Share'), color: '#2563EB' },
      ],
    }).catch(() => undefined);
    if (!res || (res.index !== 1 && res.index !== 2)) return;
    this.backupBusy = true;
    try {
      const context = this.host();
      const targets: NativeConversation[] = [];
      for (const id of ids) {
        const loaded = await this.loadSessionForShare(id);
        if (loaded) targets.push(loaded);
      }
      if (targets.length === 0) {
        this.toast(this.label('所选对话暂无可导出内容', 'Selected chats have no exportable messages'));
        return;
      }
      if (res.index === 2) {
        await shareSessionsWithSystemPanel(context, this.backup, targets, this.settings.locale);
      } else {
        const saved = await this.backup.exportToPicker(context, targets, this.settings.locale);
        if (saved) {
          this.toast(this.label(`已导出 ${targets.length} 个对话`, `Exported ${targets.length} chats`));
        }
      }
      this.resetSelection();
    } catch (err) {
      this.toast((err as Error).message || this.label('导出失败', 'Export failed'));
    } finally {
      this.backupBusy = false;
      this.trimConversationCache();
    }
  }

  @Builder
  private sidebarGroupHeader(key: string, label: string) {
    Row({ space: 6 }) {
      Text(this.historyGroupLabel(key, label)).fontSize(this.appFontSize(12))
        .lineHeight(18).fontWeight(FontWeight.Medium).layoutWeight(1)
        .fontColor($r('app.color.native_chat_action'))
    }
    .width('100%')
    .backgroundColor(Color.Transparent)
    .padding({ top: 6, right: 6, bottom: 2, left: 10 })
  }

  @Builder
  private sidebarSectionBanner(title: string, addLabel: string, onAdd: () => void) {
    Row({ space: 6 }) {
      Text(title)
        .fontSize(this.appFontSize(12.5))
        .lineHeight(18)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.native_chat_secondary'))
        .layoutWeight(1)
      if (!this.selecting) {
        Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.TEXTUAL }) {
          Text('+').fontSize(17).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_action'))
        }
        .width(26).height(26).padding(0)
        .clickEffect(NATIVE_ICON_CLICK_EFFECT)
        .accessibilityText(addLabel)
        .onClick(() => {
          triggerNativeHaptic('selection');
          onAdd();
        })
      }
    }
    .width('100%')
    .padding({ top: 8, bottom: 4, left: 10, right: 4 })
  }

  @Builder
  private characterRowMenu(card: CharacterCard) {
    Menu() {
      MenuItem(this.sidebarMenuLabel($r('app.media.native_edit'), this.label('编辑角色卡', 'Edit character')))
        .onClick(() => { this.openCharacterStudio(card.id, false); })
      MenuItem(this.sidebarMenuLabel($r('app.media.native_copy'), this.label('清空单聊记录', 'Reset chat')))
        .onClick(() => { void this.clearCharacterChatHistory(card); })
      MenuItem(this.sidebarMenuLabel($r('app.media.native_trash'), this.label('删除角色', 'Delete character'),
        $r('app.color.native_chat_error')))
        .onClick(async () => {
          if (!await this.saveStudioSnapshot((snapshot: CharacterStudioSnapshot) => deleteCharacterInSnapshot(snapshot, card.id))) return;
          this.toast(this.label(`已删除角色「${card.name}」`, `Deleted ${card.name}`));
        })
    }
    .constraintSize({ minWidth: SIDEBAR_MENU_WIDTH })
  }

  @Builder
  private projectRowMenu(group: CreationGroup) {
    Menu() {
      MenuItem(this.sidebarMenuLabel($r('app.media.native_new_chat'), this.label('新建创作会话', 'New session')))
        .onClick(() => { this.startNewCreationSession(group); })
      MenuItem(this.sidebarMenuLabel($r('app.media.native_edit'), this.label('世界书与项目设置', 'Worldbook & Settings')))
        .onClick(() => { this.openProjectStudio(group.id); })
      MenuItem(this.sidebarMenuSymbolLabel($r('sys.symbol.share'), this.label('导出项目包', 'Export project')))
        .onClick(() => { void this.exportProjectPackage(group); })
      MenuItem(this.sidebarMenuLabel($r('app.media.native_trash'), this.label('删除项目', 'Delete project'),
        $r('app.color.native_chat_error')))
        .onClick(async () => {
          if (!await this.saveStudioSnapshot((snapshot: CharacterStudioSnapshot) => deleteGroupInSnapshot(snapshot, group.id))) return;
          this.toast(this.label(`已删除项目「${group.name}」`, `Deleted ${group.name}`));
        })
    }
    .constraintSize({ minWidth: SIDEBAR_MENU_WIDTH })
  }

  @Builder
  private sidebarCharacterRow(card: CharacterCard) {
    Row({ space: 10 }) {
      NativeCharacterAvatar({
        avatarPreset: card.avatarPreset,
        avatarUri: card.avatarUri ?? '',
        characterName: card.name,
        avatarSize: 28,
      })
      Column({ space: 1 }) {
        Text(card.name)
          .fontSize(this.appFontSize(this.wide() ? 14 : 15.5))
          .fontWeight(FontWeight.Medium)
          .fontColor(this.activeCharacter()?.id === card.id
            ? $r('app.color.native_chat_blue_text') : $r('app.color.native_chat_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .constraintSize({ minHeight: this.wide() ? 40 : 44 })
    .padding({ left: 10, right: 10, top: 6, bottom: 6 })
    .borderRadius(this.wide() ? 12 : 16)
    .backgroundColor(this.activeCharacter()?.id === card.id
      ? $r('app.color.native_chat_active_session') : Color.Transparent)
    .onClick(() => {
      triggerNativeHaptic('selection');
      this.openCharacterSession(card);
    })
    .bindContextMenu(this.characterRowMenu(card), ResponseType.LongPress)
  }

  @Builder
  private sidebarProjectItem(group: CreationGroup) {
    Column({ space: 2 }) {
      Row({ space: 8 }) {
        SymbolGlyph($r('sys.symbol.folder'))
          .fontSize(16)
          .fontColor([this.activeCreationGroup()?.id === group.id
            ? $r('app.color.native_chat_blue_text') : $r('app.color.native_chat_secondary')])
        Text(group.name)
          .fontSize(this.appFontSize(this.wide() ? 14 : 15.5))
          .fontWeight(FontWeight.Medium)
          .fontColor(this.activeCreationGroup()?.id === group.id
            ? $r('app.color.native_chat_blue_text') : $r('app.color.native_chat_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        Button({ type: ButtonType.Circle, buttonStyle: ButtonStyleMode.TEXTUAL }) {
          Text('+').fontSize(16).fontColor($r('app.color.native_chat_action'))
        }
        .width(26).height(26).padding(0)
        .accessibilityText(this.label('新建创作会话', 'New creation session'))
        .onClick(() => {
          triggerNativeHaptic('selection');
          this.startNewCreationSession(group);
        })
      }
      .width('100%')
      .constraintSize({ minHeight: this.wide() ? 38 : 42 })
      .padding({ left: 10, right: 6, top: 5, bottom: 5 })
      .borderRadius(this.wide() ? 12 : 14)
      .backgroundColor(this.activeCreationGroup()?.id === group.id
        ? $r('app.color.native_chat_selected') : Color.Transparent)
      .onClick(() => {
        triggerNativeHaptic('selection');
        if (this.projectSessions(group.id).length > 0) {
          this.toggleProjectExpanded(group.id);
        } else {
          this.openProjectStudio(group.id);
        }
      })
      .bindContextMenu(this.projectRowMenu(group), ResponseType.LongPress)

      if (this.isProjectExpanded(group.id)) {
        ForEach(this.projectSessions(group.id), (sess: NativeConversation) => {
          Row({ space: 8 }) {
            Circle({ width: 5, height: 5 })
              .fill(sess.id === this.history.activeId ? $r('app.color.native_chat_blue') : $r('app.color.native_chat_action'))
            Text(this.sidebarSessionTitle(sess.title))
              .fontSize(this.appFontSize(this.wide() ? 13.5 : 14.5))
              .fontColor(sess.id === this.history.activeId
                ? $r('app.color.native_chat_blue_text') : $r('app.color.native_chat_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
          .width('100%')
          .height(36)
          .padding({ left: 26, right: 10 })
          .borderRadius(12)
          .backgroundColor(sess.id === this.history.activeId
            ? $r('app.color.native_chat_active_session') : Color.Transparent)
          .onClick(() => {
            triggerNativeHaptic('selection');
            this.activate(sess.id);
          })
          .bindContextMenu(this.sessionMenu({
            id: sess.id,
            title: sess.title,
            pinnedAt: sess.pinnedAt,
          }), ResponseType.LongPress)
        }, (sess: NativeConversation): string => `${sess.id}_${sess.updatedAt}`)
      }
    }
    .width('100%')
  }

  private openSidebarSettings(): void {
    this.getUIContext().getFocusController().clearFocus();
    this.openSettings();
  }

  private sidebarProfileName(): string {
    if (this.accountToken()) return this.account?.label || this.label('DeepSeek API 账号', 'DeepSeek API Account');
    if (this.isUsingRankAIFree()) {
      return rankChordDisplayName(this.rcSession?.user) || this.label('RankChord 账号', 'RankChord Account');
    }
    return this.settings.model.trim() || 'Nuwa';
  }

  @Builder
  private sidebarSelectionAction(icon: Resource, title: () => string, color: ResourceColor,
    enabled: () => boolean, action: () => void) {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 6 }) {
        Image(icon).width(16).height(16).colorFilter(nativeIconTint(color))
          .draggable(false).accessibilityLevel('no')
        Text(title()).fontSize(this.appFontSize(15)).fontWeight(FontWeight.Medium).fontColor(color)
      }
    }
    .height(40).layoutWeight(1).margin(2).padding({ left: 12, right: 12 }).borderRadius(14)
    .backgroundColor(Color.Transparent).opacity(enabled() ? 1 : 0.38)
    .clickEffect(NATIVE_PILL_CLICK_EFFECT)
    .enabled(enabled()).accessibilityText(title()).onClick(() => {
      triggerNativeHaptic('light');
      action();
    })
  }

  @Builder
  private drawerSearchHeader() {
    Column() {
      if (this.selecting) {
        Row({ space: 12 }) {
          Text(this.label(`已选择 ${this.selectedIds.length} 个对话`, `${this.selectedIds.length} selected`))
            .fontSize(this.appFontSize(17)).lineHeight(this.appFontSize(24))
            .fontWeight(600).layoutWeight(1).fontColor($r('app.color.native_chat_primary'))
          Row() {
            this.iconButton($r('app.media.native_close'), this.label('关闭', 'Close'),
              () => { this.resetSelection(); }, 36, 16, $r('app.color.native_chat_primary'), Color.Transparent)
          }
          .width(36).height(36).borderRadius(999).attributeModifier(this.headerCapsuleModifier)
        }
        .width('100%').height(44).padding({ left: 6, right: 2 })
      } else {
        Row({ space: 8 }) {
          Image($r('app.media.native_search')).height(16).width(16).colorFilter(nativeIconTint($r('app.color.native_chat_secondary')))
          TextInput({ text: this.searchText, placeholder: this.label('搜索对话内容...', "Search chats…") })
            .fontSize(this.appFontSize(15)).height(42).layoutWeight(1)
            .fontColor($r('app.color.native_chat_primary')).placeholderColor($r('app.color.native_chat_secondary'))
            .backgroundColor(Color.Transparent).padding(0).cancelButton({ style: CancelButtonStyle.INPUT })
            .onChange((value: string) => { this.changeSidebarQuery(value); })
        }
        .width('100%').height(44).borderRadius(999).padding({ left: 16, right: 12 })
        .attributeModifier(this.headerCapsuleModifier)
      }
    }
    .width('100%').padding({ top: 4, bottom: 6 })
    .linearGradient({
      direction: GradientDirection.Bottom,
      colors: [
        [$r('app.color.native_chat_sidebar'), 0.0],
        [$r('app.color.native_chat_sidebar_clear'), 0.35],
      ],
    })
  }

  @Builder
  private drawer(desktop: boolean = false) {
    Column() {
      if (desktop && !this.selecting) {
        Row({ space: 9 }) {
          Image($r('app.media.native_welcome_logo')).width(28).height(28).borderRadius(8).draggable(false)
          Text('Nuwa').fontSize(this.appFontSize(20)).fontWeight(FontWeight.Medium).layoutWeight(1)
            .fontColor($r('app.color.native_chat_primary'))
          this.iconButton($r('app.media.native_menu'), this.label('收起侧边栏', 'Close sidebar'),
            () => { this.setDesktopSidebar(true); }, 34)
        }
        .width('100%').height(42).padding({ left: 6 }).margin({ bottom: 10 })
        Button({ type: ButtonType.Capsule }) {
          Row({ space: 10 }) {
            Image($r('app.media.native_new_chat')).width(17).height(17)
              .colorFilter(nativeIconTint($r('app.color.native_chat_blue_text')))
            Text(this.label('开启新对话', 'New chat')).fontSize(this.appFontSize(14)).fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.native_chat_blue_text'))
          }
        }
        .width('100%').height(40).margin({ bottom: 8 }).backgroundColor($r('app.color.native_chat_selected'))
        .clickEffect(NATIVE_PILL_CLICK_EFFECT)
        .onClick(() => {
          triggerNativeHaptic('light');
          this.activate(null);
        })
      }
      // Strictly clipped upper scroll area + 20vp bottom fade lip sitting strictly ABOVE the opaque footer.
      Stack({ alignContent: Alignment.Bottom }) {
        Navigation(this.drawerNavStack) {
          List({ space: 2, scroller: this.sidebarScroller }) {
            // Section 1: Characters (角色)
            if (!this.selecting) {
              if (this.studioReadError) {
                ListItem() {
                  Text(this.label('工作室读取失败 · 点此重试', 'Studio unavailable · Tap to retry'))
                    .fontSize(this.appFontSize(13)).fontColor($r('app.color.native_chat_error')).padding(10)
                    .onClick(() => { void this.loadStudio(this.host()); })
                }
              }
              ListItem() {
                this.sidebarSectionBanner(this.label('角色', 'Characters'), this.label('新建角色', 'New character'), () => {
                  this.openCharacterStudio('', true);
                })
              }
              ForEach(this.filteredSidebarCharacters(), (card: CharacterCard) => {
                ListItem() {
                  this.sidebarCharacterRow(card)
                }
              }, (card: CharacterCard): string => `char_${card.id}_${card.updatedAt}`)

              // Section 2: Creation Projects (项目)
              ListItem() {
                this.sidebarSectionBanner(this.label('项目', 'Projects'), this.label('新建创作项目', 'New project'), () => {
                  this.openProjectStudio('');
                })
              }
              ForEach(this.filteredSidebarProjects(), (group: CreationGroup) => {
                ListItem() {
                  this.sidebarProjectItem(group)
                }
              }, (group: CreationGroup): string => `proj_${group.id}_${group.updatedAt}_${this.projectSessions(group.id).length}`)

              // Section 3: Plain Chats (聊天)
              ListItem() {
                this.sidebarSectionBanner(this.label('聊天', 'Chats'), this.label('开启新对话', 'New chat'), () => {
                  this.activate(null);
                  if (!this.wide()) this.setDrawer(false);
                })
              }
            }

            if (this.sidebarPreparing || (this.sidebarSearching && !this.sidebarRows.length)) {
              ListItem() {
                Text(this.sidebarPreparing ? this.label('正在加载会话…', 'Loading chats…')
                  : this.label('正在搜索会话…', 'Searching chats…'))
                  .fontSize(this.appFontSize(14)).fontColor($r('app.color.native_chat_secondary')).padding(14)
              }
            } else if ((this.sidebarSessions ?? []).length === 0) {
              if (!this.sidebarQuery && this.studioSnapshot.characters.length === 0 && this.studioSnapshot.creationGroups.length === 0) {
                ListItem() {
                  Column({ space: 8 }) {
                    Text(this.label('暂无对话', "No chats yet")).fontSize(this.appFontSize(15)).fontWeight(FontWeight.Medium).fontColor($r('app.color.native_chat_primary'))
                    Text(this.label('你与 Nuwa 的对话\n将展示在这里', 'Your chats with Nuwa will appear here'))
                      .textAlign(TextAlign.Center).fontSize(this.appFontSize(13))
                      .fontColor($r('app.color.native_chat_secondary'))
                    Button(this.label('开启新对话', "New chat"), { buttonStyle: ButtonStyleMode.TEXTUAL })
                      .fontSize(this.appFontSize(14)).onClick(() => { this.activate(null); })
                  }
                  .width('100%').padding({ top: 20 })
                }
              }
            } else if (!this.sidebarRows.length && this.filteredSidebarCharacters().length === 0 && this.filteredSidebarProjects().length === 0) {
              ListItem() {
                Text(this.label('未找到匹配的对话', "No matching chats")).fontSize(this.appFontSize(14)).fontColor($r('app.color.native_chat_secondary')).padding(14)
              }
            }
            ForEach(this.sidebarSections, (section: NativeSidebarSection) => {
              ListItemGroup({ header: this.sidebarGroupHeader(section.key, section.label), space: 2 }) {
                ForEach(this.sidebarSectionRows(section.key), (row: NativeSidebarRow) => {
                  ListItem() {
                    if (row.session) {
                      this.drawerItem(row.session)
                    }
                  }
                }, (row: NativeSidebarRow): string => row.key)
              }
            }, (section: NativeSidebarSection): string => section.key)
          }
          .width('100%').height('100%').scrollBar(BarState.Off)
          .contentStartOffset(56).contentEndOffset(24)
          .onAreaChange((_old: Area, area: Area) => {
            if (!desktop && !this.sidebarDrawerReady && Number(area.height) > 0) {
              this.sidebarDrawerReady = true;
              this.restoreSidebarDrawerPosition();
            }
          })
          .onDisAppear(() => {
            if (!desktop) {
              this.sidebarDrawerReady = false;
              this.sidebarDrawerFirst = undefined;
            }
          })
          .onScroll((offset: number) => {
            if (!desktop && offset !== 0) this.rememberSidebarDrawerPosition();
          })
          .onScrollVisibleContentChange((first: VisibleListContentInfo, last: VisibleListContentInfo) => {
            if (!desktop) this.sidebarDrawerFirst = first;
            this.maybeLoadSidebarPage(visibleSidebarRowIndex(this.sidebarSections, last.index, last.itemIndexInGroup));
          })
          .onReachEnd(() => {
            this.maybeLoadSidebarPage(this.sidebarRows.length - 1);
          })
        }
        .mode(NavigationMode.Stack)
        .titleMode(NavigationTitleMode.Mini)
        .hideBackButton(true)
        .hideToolBar(true)
        .title({
          builder: (): void => { this.drawerSearchHeader(); },
          height: 54,
        }, {
          backgroundColor: Color.Transparent,
          barStyle: BarStyle.STACK,
        })
        .width('100%').height('100%').backgroundColor(Color.Transparent)

        Column()
          .width('100%')
          .height(20)
          .hitTestBehavior(HitTestMode.None)
          .linearGradient({
            direction: GradientDirection.Top,
            colors: [
              [$r('app.color.native_chat_sidebar'), 0.0],
              [$r('app.color.native_chat_sidebar_clear'), 1.0],
            ],
          })
      }
      .layoutWeight(1).width('100%').clip(true)

      // 100% solid opaque bottom footer bar — eliminates any scrolled-row bleed behind or below user profile info.
      Column() {
        Divider().strokeWidth(0.5).color($r('app.color.native_chat_stroke')).opacity(0.65)
        if (this.selecting) {
          Row() {
            this.sidebarSelectionAction($r('app.media.native_pin'),
              () => this.allPinned() ? this.label('取消置顶', 'Unpin') : this.label('置顶', 'Pin'),
              $r('app.color.native_chat_primary'), () => this.canPinSidebarSelection(),
              () => { void this.pinSidebarSelection(); })
            Divider().vertical(true).height(18).strokeWidth(0.75).color($r('app.color.native_chat_stroke'))
            Button({ type: ButtonType.Normal }) {
              Row({ space: 6 }) {
                SymbolGlyph($r('sys.symbol.share'))
                  .fontSize(15).fontWeight(FontWeight.Medium)
                  .fontColor([$r('app.color.native_chat_primary')])
                  .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                Text(this.label('导出', 'Export'))
                  .fontSize(this.appFontSize(15)).fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.native_chat_primary'))
              }
            }
            .height(44).layoutWeight(1).margin(2).padding({ left: 10, right: 10 }).borderRadius(10)
            .backgroundColor(Color.Transparent).opacity(this.selectedIds.length > 0 && !this.backupBusy ? 1 : 0.38)
            .clickEffect(NATIVE_PILL_CLICK_EFFECT)
            .enabled(this.selectedIds.length > 0 && !this.backupBusy)
            .onClick(() => {
              triggerNativeHaptic('light');
              void this.exportSidebarSelection();
            })
            Divider().vertical(true).height(18).strokeWidth(0.75).color($r('app.color.native_chat_stroke'))
            this.sidebarSelectionAction($r('app.media.native_trash'), () => this.label('删除', 'Delete'),
              $r('app.color.native_chat_error'), () => this.selectedIds.length > 0,
              () => { this.deleteSessions(this.selectedIds, 'batch'); })
          }
          .height(44).width('100%')
        } else {
          Row({ space: 10 }) {
            Row({ space: 10 }) {
              Image(this.isUsingRankAIFree()
                ? this.rankChordAvatarSource()
                : (this.accountToken() ? $r('app.media.native_deepseek_logo') : $r('app.media.native_welcome_logo')))
                .alt(this.accountToken() ? $r('app.media.native_deepseek_logo') : $r('app.media.native_welcome_logo'))
                .width(34).height(34).borderRadius(17).objectFit(ImageFit.Cover)
                .border({ width: !this.isUsingRankAIFree() && !!this.accountToken() ? 0.75 : 0, color: $r('app.color.native_chat_stroke') })
                .draggable(false).accessibilityLevel('no')
              Text(this.sidebarProfileName()).fontSize(this.appFontSize(15.5)).fontWeight(FontWeight.Medium)
                .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).fontColor($r('app.color.native_chat_primary'))
                .flexShrink(1)
            }
            .flexShrink(1).alignItems(VerticalAlign.Center)

            if (this.visibleBalanceFormatted().length > 0) {
              Button({ type: ButtonType.Capsule }) {
                Text(this.visibleBalanceFormatted()).fontSize(this.appFontSize(12)).fontWeight(FontWeight.Medium)
                  .maxLines(1).lineHeight(this.appFontSize(18))
                  .fontColor(this.lowBalance() ? $r('app.color.native_settings_balance_low') :
                    $r('app.color.native_settings_balance'))
              }
              .height(24).padding({ left: 8, right: 8 })
              .backgroundColor(this.lowBalance() ? $r('app.color.native_settings_balance_low_bg') :
                $r('app.color.native_settings_balance_bg'))
              .clickEffect(NATIVE_PILL_CLICK_EFFECT)
              .accessibilityText(this.label(`账户余额：${this.visibleBalanceFormatted()}（点击充值）`,
                `Account balance: ${this.visibleBalanceFormatted()} (tap to top up)`))
              .onClick(() => {
                triggerNativeHaptic('light');
                if (this.isUsingRankAIFree()) {
                  this.openSettings('balance');
                  return;
                }
                void this.openLink('https://platform.deepseek.com/top_up');
              })
            }

            Blank()

            Text('⋯').fontSize(18).fontColor($r('app.color.native_chat_action'))
              .padding({ left: 4 }).accessibilityLevel('no')
          }
          .height(50).width('100%').padding({ left: 4, right: 4 }).borderRadius(14)
          .clickEffect(NATIVE_CARD_CLICK_EFFECT)
          .focusable(true)
          .accessibilityText(this.sidebarProfileName())
          .accessibilityDescription(this.label('打开设置', 'Open settings'))
          .onClick(() => {
            triggerNativeHaptic('light');
            this.openSidebarSettings();
          })
        }
      }
      .width('100%')
      .padding({ top: 4, bottom: 10 })
      .backgroundColor($r('app.color.native_chat_sidebar'))
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    }
    .width(desktop ? this.desktopSidebarWidth() : this.drawerWidth()).height('100%')
    .padding({ left: 16, right: SIDEBAR_END_PADDING, top: 10, bottom: 0 })
    .backgroundColor($r('app.color.native_chat_sidebar'))
  }

  @Builder
  private messagePager(earlier: boolean) {
    Row({ space: 8 }) {
      Button(earlier ? this.label(`加载更早消息（还有 ${this.earlierCount} 条）`,
        `Load earlier messages (${this.earlierCount} more)`) :
        this.label(`加载后续消息（还有 ${this.laterCount} 条）`, `Load later messages (${this.laterCount} more)`),
        { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
        .height(32).fontSize(this.appFontSize(12)).border({ width: 1, color: $r('app.color.native_chat_stroke') })
        .fontColor($r('app.color.native_chat_secondary')).onClick(() => { this.loadMoreMessages(earlier); })
      if (!earlier) {
        Button(this.label('回到底部', 'Back to bottom'), { type: ButtonType.Capsule, buttonStyle: ButtonStyleMode.TEXTUAL })
          .height(32).fontSize(this.appFontSize(12)).border({ width: 1, color: $r('app.color.native_chat_blue') })
          .fontColor($r('app.color.native_chat_blue_text')).onClick(() => { this.jumpToNewestMessages(); })
      }
    }
    .width('100%').justifyContent(FlexAlign.Center).padding({ top: 16, bottom: 8 })
  }

  @Builder
  private creationComposerStrip(group: CreationGroup) {
    Scroll() {
      Row({ space: 6 }) {
        Button(this.label('世界书', 'Worldbook'), { type: ButtonType.Capsule })
          .height(28)
          .fontSize(this.appFontSize(12))
          .backgroundColor($r('app.color.native_chat_selected'))
          .fontColor($r('app.color.native_chat_blue_text'))
          .onClick(() => {
            triggerNativeHaptic('selection');
            this.openProjectStudio(group.id);
          })
        ForEach(this.projectCast(group), (card: CharacterCard) => {
          Button(`@${card.name}`, { type: ButtonType.Capsule })
            .height(28)
            .fontSize(this.appFontSize(12))
            .backgroundColor($r('app.color.native_chat_surface'))
            .fontColor($r('app.color.native_chat_primary'))
            .border({ width: 0.75, color: $r('app.color.native_chat_stroke') })
            .onClick(() => {
              triggerNativeHaptic('selection');
              this.insertCharacterMention(card);
            })
        }, (card: CharacterCard): string => card.id)
      }
      .padding({ left: 4, right: 4 })
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Off)
    .width('100%')
  }

  @Builder
  private composerContainer() {
    Column({ space: 8 }) {
      if (this.activeCreationGroup()) {
        this.creationComposerStrip(this.activeCreationGroup()!)
      }
      this.composer()
      if (this.inlineCameraOpen && !this.compact()) {
        NativeInlineCameraCard({
          locale: this.settings.locale,
          viewportHeight: this.viewportHeight,
          viewportWidth: this.viewportWidth,
          pageVisible: this.visible,
          capturedPhoto: this.$pendingInlinePhoto,
          onUsePhoto: (photo: NativeCapturedCameraPhoto): void => {
            this.commitInlineCapturedPhoto(photo, false);
          },
          onClose: (): void => {
            this.closeInlineCamera(true);
          },
          onOpenSystemCamera: (useFront: boolean): void => {
            this.closeInlineCamera(true);
            void this.openSystemCameraFallback(useFront);
          },
        })
        .transition(nativeFloatingBarTransition())
      }
    }
    .width('100%').constraintSize({ maxWidth: this.wide() ? (this.viewportWidth >= 1024 ? 808 : 680) : 808 })
    .opacity(this.isHoldOverlayVisible() ? 0 : 1)
    .animation({ curve: nativeSpringCurve(0.22, 0.88) })
    .padding({
      left: this.wide() ? 16 : this.compact() ? 6 : 12,
      right: this.wide() ? 16 : this.compact() ? 6 : 12,
      bottom: this.wide() && this.viewportHeight <= 500 ? 16 : this.compact() ? 6 : 12,
    })
    .onAreaChange((_old: Area, area: Area) => {
      const h = Number(area.height);
      if (Number.isFinite(h) && h > 40 && Math.abs(h - this.composerHeight) >= 2) {
        this.composerHeight = h;
      }
    })
  }

  private centeredComposer(): boolean {
    return this.wide() && this.loaded && this.history.activeId === null;
  }

  private floatingImmersiveChat(): boolean {
    return !this.compact() && this.loaded && !this.status && this.history.activeId !== null &&
      !this.session()?.unloaded && !this.session()?.unreadable;
  }

  @Builder
  private unreadableChat(id: string) {
    Column({ space: 8 }) {
      if (this.retryingConversationIds.includes(id)) {
        LoadingProgress().width(28).height(28).color($r('app.color.native_chat_blue'))
          .accessibilityText(this.label('正在读取对话', 'Loading chat'))
      } else {
        Text(this.label('对话加载失败，请重试', 'Unable to load this chat. Please try again.'))
          .fontColor($r('app.color.native_chat_secondary'))
        Button(this.label('重试', 'Retry')).id('nuwa-retry-chat').fontSize(this.appFontSize(14))
          .enabled(this.canModifyHistory() && !this.deletingSessions).onClick(() => { void this.retryConversation(id); })
      }
    }
    .layoutWeight(1).width('100%').justifyContent(FlexAlign.Center)
  }

  @Builder
  private transcriptList(id: string, floatingChrome: boolean = false) {
    List({
      scroller: this.scroller,
      initialIndex: Math.max(0, this.messageList.totalCount() - 1 + Number(this.earlierCount > 0)),
    }) {
      if (this.earlierCount > 0) {
        ListItem() { this.messagePager(true) }
      }
      LazyForEach(this.messageList, (row: NativeMessageRow) => {
        ListItem() {
          if (row.message.role === 'user') {
            this.userMessage(row.message, row.index)
          } else {
            Column({ space: 0 }) {
              NativeAssistantMessageRow({
                row,
                content: (message: () => NativeConversationMessage, index: number): void => {
                  this.assistantMessage(message, index)
                },
              })
              if (this.compactedSpanEndingAt(row.message.id)) {
                NativeCompactionTimelineCard({
                  spanTitle: this.compactedSpanEndingAt(row.message.id)?.title ?? '',
                  coveredRounds: this.compactedSpanEndingAt(row.message.id)?.coveredRounds ?? 0,
                  locale: this.settings.locale,
                  fontScale: this.appFontScale(),
                  onTap: (): void => { this.openContextSheet(); },
                })
              }
            }
            .width('100%')
            .borderRadius(10)
            .backgroundColor(
              this.blinkingJumpMessageId === row.message.id && this.blinkingJumpPhaseOn
                ? 'rgba(37, 99, 235, 0.14)'
                : Color.Transparent
            )
          }
        }
      }, (row: NativeMessageRow): string => row.key.toString())
      if (this.laterCount > 0) {
        ListItem() { this.messagePager(false) }
      }
    }
    .width('100%').constraintSize({ maxWidth: this.viewportWidth >= 1024 ? 792 : 680 })
    .height(floatingChrome ? '100%' : undefined)
    .layoutWeight(floatingChrome ? 0 : 1).scrollBar(BarState.Auto)
    .cachedCount(isHarmonyLowPerfDevice() ? 2 : 4).onScrollIndex((start: number) => {
      if (this.history.activeId === id) this.firstVisibleRow = start;
    })
    .onAppear(() => {
      if (this.history.activeId === id) {
        if (!this.applyPendingJumpIfReady()) {
          this.scrollToLatest();
        }
      }
    })
    .onScrollFrameBegin((offset: number, _state: ScrollState): OnScrollFrameBeginHandlerResult => {
      if (this.isPushingUpNewChat || (this.pullUpActive && offset > 0)) {
        return { offsetRemain: 0 };
      }
      return { offsetRemain: offset };
    })
    .onTouch((event: TouchEvent) => {
      if (this.history.activeId === id) this.handleTranscriptPullTouch(event);
    })
    .onWillScroll((_offset: number, _state: ScrollState, source: ScrollSource) => {
      if (this.history.activeId === id) this.cancelLatestScrollOnInput(source);
    })
    .onDidScroll((offset: number, state: ScrollState) => {
      if (this.history.activeId === id) this.observeMessageScroll(offset, state);
    })
    .onAreaChange((_old: Area, area: Area) => {
      if (this.history.activeId !== id) return;
      const height = Number(area.height);
      if (height > 0) this.contentAreaHeightVp = height;
      if (height !== this.listViewportHeight) {
        this.listViewportHeight = height;
        if (!this.editId && this.followLatest && this.laterCount === 0) this.scrollToLatest();
      }
    })
    .translate({
      y: this.isPushingUpNewChat
        ? -this.pushUpStartOffsetVp - Math.max(600, this.contentAreaHeightVp) * 0.90 * this.pushUpProgress
        : -this.rubberBandPullUpVp(this.pullUpRawVp),
    })
    .scale(this.isPushingUpNewChat
      ? { x: 1 - 0.025 * this.pushUpProgress, y: 1 - 0.025 * this.pushUpProgress }
      : { x: 1, y: 1 })
    .opacity(this.isPushingUpNewChat
      ? Math.max(0, Math.min(1, 1 - (this.pushUpProgress - 0.12) / 0.68))
      : 1)
    .contentStartOffset(floatingChrome && this.viewportHeight > 260 ? (this.chatHeaderHeight() + 12) : 0)
    .contentEndOffset(floatingChrome && this.viewportHeight > 260 ? Math.max(124, this.composerHeight + 14) : 16)
    .padding({ left: 20, right: 20 })
  }

  @Builder
  private pullUpNewChatPill() {
    if (this.pullUpRawVp > 6) {
      Row({ space: 7 }) {
        Stack({ alignContent: Alignment.Center }) {
          if (this.pullUpReady) {
            Image($r('app.media.native_new_chat'))
              .width(15)
              .height(15)
              .colorFilter(nativeIconTint($r('app.color.native_chat_blue_text')))
              .draggable(false)
          } else {
            Canvas(this.pullUpArcCtx)
              .width(15)
              .height(15)
              .onReady(() => {
                this.pullUpArcReady = true;
                this.drawPullUpArc(this.pullUpRawVp / 168);
              })
          }
        }
        .width(16)
        .height(16)

        Text(this.pullUpReady
          ? this.label('松手创建新对话', 'Release to start new chat')
          : this.label('继续上滑创建新对话', 'Pull up for new chat'))
          .fontSize(this.appFontSize(13))
          .fontWeight(this.pullUpReady ? FontWeight.Medium : FontWeight.Normal)
          .fontColor(this.pullUpReady ? $r('app.color.native_chat_blue_text') : $r('app.color.native_chat_secondary'))
          .maxLines(1)
      }
      .padding({ left: 14, right: 14, top: 8, bottom: 8 })
      .borderRadius(999)
      .backgroundColor(this.pullUpReady ? $r('app.color.native_chat_selected') : $r('app.color.native_chat_surface'))
      .border({
        width: 0.85,
        color: this.pullUpReady ? '#8C3964FE' : $r('app.color.native_chat_stroke'),
      })
      .shadow({ radius: 12, offsetY: 4, color: '#18000000' })
      .scale(this.pullUpReady
        ? { x: 1.04, y: 1.04 }
        : { x: 0.94 + 0.06 * Math.min(1, this.pullUpRawVp / 168), y: 0.94 + 0.06 * Math.min(1, this.pullUpRawVp / 168) })
      .opacity(Math.min(1, (this.pullUpRawVp / 168) * 1.45))
      .translate({
        y: (1 - Math.min(1, this.pullUpRawVp / 168)) * 16 - this.rubberBandPullUpVp(this.pullUpRawVp) * 0.22,
      })
      .animation({ duration: 140, curve: Curve.EaseOut })
      .margin({ bottom: Math.max(108, this.composerHeight + 12) })
      .hitTestBehavior(HitTestMode.None)
    }
  }

  @Builder
  private contextMemorySheetPage() {
    NativeContextMemorySheet({
      session: this.session() ?? null,
      stats: this.activeContextStats(),
      compactProgress: this.activeCompactSessionId === (this.history.activeId ?? '')
        ? this.activeCompactProgress : null,
      ttsMuted: this.settings.ttsMuted,
      isReading: !!this.readingId,
      sessionAutoCompact: this.currentSessionAutoCompact(),
      locale: this.settings.locale,
      fontScale: this.appFontScale(),
      compact: this.compact(),
      onClose: (): void => { this.contextSheetVisible = false; },
      onToggleTtsMuted: (): void => {
        this.settings.ttsMuted = !this.settings.ttsMuted;
        if (this.settings.ttsMuted && this.readingId) {
          this.stopReadAloud();
        }
        void this.saveSettings();
      },
      onStopReading: (): void => { this.stopReadAloud(); },
      onToggleAutoCompact: (enabled: boolean): void => { this.toggleActiveSessionAutoCompact(enabled); },
      onManualCompact: (): void => { this.startManualCompaction(); },
      onStopCompact: (): void => { this.stopActiveCompaction(); },
      onCopyHandoff: (): void => { this.copySessionHandoff(); },
      onStartHandoffChat: (): void => { this.startSessionHandoffNewChat(); },
      onExportRounds: (indices: number[], asMd: boolean, viaShare: boolean): void => {
        void this.exportSelectedSessionRounds(indices, asMd, viaShare);
      },
      onUpdateSpanSummary: (spanId: string, summary: string): void => {
        this.updateActiveCompactionSpan(spanId, summary);
      },
      onDisableSpan: (spanId: string): void => { this.disableActiveCompactionSpan(spanId); },
      onUndoDisableSpans: (): void => { this.undoDisabledCompactionSpans(); },
    })
  }

  private auxiliarySheetOptions(maxHeightRatio: number = 0.86): SheetOptions {
    const wide = this.wide();
    return {
      preferType: wide ? SheetType.CENTER : SheetType.BOTTOM,
      width: wide ? 480 : undefined,
      height: wide
        ? Math.min(640, Math.max(280, this.viewportHeight - 40))
        : Math.max(260, Math.min(Math.max(260, this.viewportHeight - 28), Math.round(this.viewportHeight * maxHeightRatio))),
      blurStyle: getEffectiveHarmonyVisualTier() === 'visual' ? BlurStyle.Thick : BlurStyle.NONE,
      backgroundColor: getEffectiveHarmonyVisualTier() === 'visual' && isImmersiveMaterialAvailable()
        ? Color.Transparent
        : $r('app.color.native_chat_sidebar'),
      dragBar: false,
      showClose: false,
    };
  }

  private shouldShowChatHeader(): boolean {
    return this.wide() || this.viewportHeight > 180;
  }

  private chatHeaderHeight(): number {
    return this.wide() ? 60 : this.compact() ? 40 : 58;
  }

  @Builder
  private floatingNavHeader() {
    Column() {
      if (this.wide()) {
        this.desktopHeader()
      } else if (this.viewportHeight > 180) {
        this.header()
      }
    }
    .width('100%').alignItems(HorizontalAlign.Center)
  }

  @Builder
  private chatEdgeFadesAndScrollPill() {
    Column()
      .width('100%')
      .height(this.chatHeaderHeight() + 30)
      .position({ top: 0, left: 0, right: 0 })
      .opacity(this.isPushingUpNewChat ? Math.max(0, 1 - this.pushUpProgress) : 1)
      .linearGradient({
        direction: GradientDirection.Bottom,
        colors: [
          [$r('app.color.native_chat_bg'), 0.0],
          [$r('app.color.native_chat_bg'), 0.56],
          [$r('app.color.native_chat_bg_fade'), 0.78],
          [$r('app.color.native_chat_bg_clear'), 1.0],
        ],
      })
      .hitTestBehavior(HitTestMode.None)

    Column()
      .width('100%')
      .height(Math.max(114, this.composerHeight + 22))
      .opacity(this.isPushingUpNewChat ? Math.max(0, 1 - this.pushUpProgress) : 1)
      .linearGradient({
        direction: GradientDirection.Top,
        colors: [
          [$r('app.color.native_chat_bg'), 0.0],
          [$r('app.color.native_chat_bg_fade'), 0.52],
          [$r('app.color.native_chat_bg_clear'), 1.0],
        ],
      })
      .hitTestBehavior(HitTestMode.None)

    if ((!this.followLatest || this.laterCount > 0) && !this.isPushingUpNewChat && this.pullUpRawVp <= 6) {
      Row() {
        Button({ type: ButtonType.Circle }) {
          Image($r('app.media.native_chevron_down'))
            .width(16)
            .height(16)
            .colorFilter(nativeIconTint($r('app.color.native_chat_primary')))
            .draggable(false)
        }
        .width(36)
        .height(36)
        .padding(0)
        .borderRadius(999)
        .attributeModifier(this.glassControlModifier)
        .clickEffect(NATIVE_ICON_CLICK_EFFECT)
        .accessibilityText(this.label('回到底部', 'Scroll to bottom'))
        .onClick(() => {
          triggerNativeHaptic('light');
          this.jumpToNewestMessages();
        })
      }
      .margin({ bottom: Math.max(104, this.composerHeight + 10) })
      .transition(nativeActionButtonTransition())
    }
  }

  @Builder
  private chatPage() {
    Column() {
      Stack({ alignContent: Alignment.Bottom }) {
        Navigation(this.navPathStack) {
          if (this.floatingImmersiveChat()) {
            Stack({ alignContent: Alignment.Bottom }) {
              if (this.isPushingUpNewChat) {
                Column() {
                  this.welcome(true)
                }
                .width('100%')
                .height('100%')
                .padding({ top: this.chatHeaderHeight(), bottom: Math.max(108, this.composerHeight) })
                .translate({ y: Math.max(600, this.contentAreaHeightVp) * 0.72 * (1 - this.pushUpProgress) })
                .opacity(Math.max(0, Math.min(1, (this.pushUpProgress - 0.05) / 0.45)))
                .scale({ x: 0.95 + 0.05 * this.pushUpProgress, y: 0.95 + 0.05 * this.pushUpProgress })
                .hitTestBehavior(HitTestMode.None)
              }

              Column() {
                ForEach([this.history.activeId ?? ''], (id: string) => {
                  this.transcriptList(id, true)
                }, (id: string): string => id)
              }
              .width('100%').height('100%').alignItems(HorizontalAlign.Center)

              this.chatEdgeFadesAndScrollPill()
              this.pullUpNewChatPill()

          if (this.loaded && (this.historySaveError || this.migrationReloadFailed)) {
            Column() {
              Row({ space: 12 }) {
                Text(this.migrationReloadFailed ? this.label('无法读取导入的对话，请重试', 'Unable to load imported chats. Please retry.') :
                  this.label('对话或附件尚未保存到本机，关闭页面可能丢失，请重试',
                    'Chats or attachments have not been saved locally. Closing this page may lose them. Please retry.'))
                  .fontSize(this.appFontSize(14)).fontColor($r('app.color.native_chat_primary')).layoutWeight(1)
                Button(this.label('重试', 'Retry'), { type: ButtonType.Capsule })
                  .fontSize(this.appFontSize(13)).fontColor($r('app.color.native_chat_primary')).height(30)
                  .backgroundColor($r('app.color.native_chat_surface'))
                  .border({ width: 1, color: $r('app.color.native_chat_stroke') })
                  .enabled(!this.backupBusy && !this.reloadingMigratedHistory).onClick(() => { this.retryHistorySave(); })
              }
              .width('100%').constraintSize({ maxWidth: 680 }).padding({ left: 16, right: 16, top: 8, bottom: 8 })
              .borderRadius(16).attributeModifier(this.composerElevatedModifier)
            }
            .width('100%').alignItems(HorizontalAlign.Center)
            .position({ top: this.chatHeaderHeight() + 4, left: 0, right: 0 })
            .padding({ left: 14, right: 14 })
          }

          Column() {
            this.composerContainer()
          }
          .width('100%').alignItems(HorizontalAlign.Center)
        }
        .width('100%').height('100%')
      } else {
        Column() {
          if (this.shouldShowChatHeader()) {
            Blank().height(this.chatHeaderHeight())
          }
          if (this.loaded && (this.historySaveError || this.migrationReloadFailed)) {
            Row({ space: 12 }) {
              Text(this.migrationReloadFailed ? this.label('无法读取导入的对话，请重试', 'Unable to load imported chats. Please retry.') :
                this.label('对话或附件尚未保存到本机，关闭页面可能丢失，请重试',
                  'Chats or attachments have not been saved locally. Closing this page may lose them. Please retry.'))
                .fontSize(this.appFontSize(14)).fontColor($r('app.color.native_chat_primary')).layoutWeight(1)
              Button(this.label('重试', 'Retry'), { type: ButtonType.Capsule })
                .fontSize(this.appFontSize(13)).fontColor($r('app.color.native_chat_primary')).height(30)
                .backgroundColor($r('app.color.native_chat_surface'))
                .border({ width: 1, color: $r('app.color.native_chat_stroke') })
                .enabled(!this.backupBusy && !this.reloadingMigratedHistory).onClick(() => { this.retryHistorySave(); })
            }
            .width('100%').constraintSize({ maxWidth: 680 }).padding({ left: 16, right: 16, top: 12, bottom: 12 })
          }
          if (!this.loaded) {
            Column({ space: 8 }) {
              if (this.status) {
                Text(this.status).fontColor($r('app.color.native_chat_secondary'))
                Button(this.label('重试', "Retry")).fontSize(this.appFontSize(14)).onClick(() => { void this.load(); })
              } else {
                LoadingProgress().width(28).height(28).color($r('app.color.native_chat_blue'))
              }
            }
            .layoutWeight(1).width('100%').justifyContent(FlexAlign.Center)
          } else if (this.session()?.unloaded) {
            Column() {
              LoadingProgress().width(28).height(28).color($r('app.color.native_chat_blue'))
            }
            .layoutWeight(1).width('100%').justifyContent(FlexAlign.Center)
          } else if (this.session()?.unreadable) {
            this.unreadableChat(this.history.activeId ?? '')
          } else if (this.history.activeId === null) {
            if (this.centeredComposer()) {
              Column({ space: this.viewportHeight <= 500 ? 18 : 26 }) {
                this.welcome(false)
                this.composerContainer()
              }
              .width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
            } else {
              this.welcome()
            }
          } else {
            ForEach([this.history.activeId ?? ''], (id: string) => {
              this.transcriptList(id, false)
            }, (id: string): string => id)
          }
          if (this.loaded && this.status) {
            Text(this.status).fontSize(this.appFontSize(13)).fontColor($r('app.color.native_chat_error'))
              .width('100%').padding({ left: 16, right: 16, bottom: 4 })
          }
          if (!this.centeredComposer() && !this.session()?.unreadable) {
            this.composerContainer()
          }
        }
        .width('100%').height('100%')
      }
    }
        .mode(NavigationMode.Stack)
        .titleMode(NavigationTitleMode.Mini)
        .hideBackButton(true)
        .hideToolBar(true)
        .hideTitleBar(!this.shouldShowChatHeader())
        .title({
          builder: (): void => { this.floatingNavHeader(); },
          height: this.chatHeaderHeight(),
        }, {
          backgroundColor: Color.Transparent,
          barStyle: BarStyle.STACK,
        })
        .width('100%').height('100%').backgroundColor($r('app.color.native_chat_bg'))
        .bindSheet($$this.settingsVisible, this.settingsPage(), this.settingsSheetOptions())

        NativeHoldVoiceOverlay({
          active: this.isHoldOverlayVisible(),
          transcribing: this.voiceInputPhase === 'transcribing',
          canceling: this.holdVoiceCanceling && this.voiceInputPhase === 'recording',
          level: this.voiceLevel,
          locale: this.settings.locale,
        })

        Column()
          .width(0).height(0)
          .bindSheet($$this.billingSheetVisible, this.billingSheetPage(), this.billingSheetOptions())
        Column()
          .width(0).height(0)
          .bindSheet($$this.characterStudioSheetVisible, this.characterStudioSheetPage(), this.auxiliarySheetOptions(0.92))
        Column()
          .width(0).height(0)
          .bindSheet($$this.projectStudioSheetVisible, this.projectStudioSheetPage(), this.auxiliarySheetOptions(0.92))
      }
      .width('100%').height('100%')
      .bindSheet($$this.contextSheetVisible, this.contextMemorySheetPage(), this.auxiliarySheetOptions(0.86))
    }
    .width('100%').height('100%')
  }

  @Builder
  private characterStudioSheetPage() {
    NativeCharacterStudioSheet({
      snapshot: this.studioSnapshot,
      initialCharacterId: this.characterStudioInitialId,
      openNewEditor: this.characterStudioOpenNew,
      canExtractFromActiveSession: this.history.activeId !== null && this.messages().length >= 2,
      fontScale: this.appFontScale(),
      locale: this.settings.locale,
      onSaveCharacter: (card: CharacterCard, groupName: string, entries: WorldbookEntry[]): Promise<boolean> =>
        this.saveCharacterWithLore(card, groupName, entries),
      onDeleteCharacter: (id: string): Promise<boolean> =>
        this.saveStudioSnapshot((current: CharacterStudioSnapshot) => deleteCharacterInSnapshot(current, id)),
      onStartCharacterChat: (card: CharacterCard): Promise<boolean> => this.openCharacterSession(card),
      onSaveMemory: (memory: CharacterMemoryEntry): Promise<boolean> =>
        this.saveStudioSnapshot((current: CharacterStudioSnapshot) => upsertMemoryInSnapshot(current, memory)),
      onDeleteMemory: (characterId: string, memoryId: string): Promise<boolean> =>
        this.saveStudioSnapshot((current: CharacterStudioSnapshot) => deleteMemoryInSnapshot(current, characterId, memoryId)),
      onExtractMemories: (card: CharacterCard): Promise<number> => {
        return this.extractCharacterMemoriesFromSession(card);
      },
      onImportCharacterCardUri: (uri: string, fileName: string): Promise<ImportedCharacterDraft | undefined> => {
        return this.importCharacterCardFromUri(uri, fileName);
      },
      onSaveAvatarFromUri: (uri: string): Promise<string | undefined> => {
        return this.saveCharacterAvatarFromUri(uri);
      },
      onSaveAvatarBytes: (bytes: Uint8Array, ext: string): Promise<string> => this.saveCharacterAvatarBytes(bytes, ext),
      onToast: (msg: string): void => { this.toast(msg); },
      onClose: (): void => { this.characterStudioSheetVisible = false; },
    })
  }

  @Builder
  private projectStudioSheetPage() {
    NativeCreationProjectSheet({
      snapshot: this.studioSnapshot,
      groupId: this.projectStudioGroupId,
      fontScale: this.appFontScale(),
      locale: this.settings.locale,
      onSaveGroup: (group: CreationGroup): Promise<boolean> =>
        this.saveStudioSnapshot((current: CharacterStudioSnapshot) => upsertGroupInSnapshot(current, group)),
      onDeleteGroup: (id: string): Promise<boolean> =>
        this.saveStudioSnapshot((current: CharacterStudioSnapshot) => deleteGroupInSnapshot(current, id)),
      onStartCreationSession: (group: CreationGroup): Promise<boolean> => this.startNewCreationSession(group),
      onSaveWorldbook: (entry: WorldbookEntry): Promise<boolean> =>
        this.saveStudioSnapshot((current: CharacterStudioSnapshot) => upsertWorldbookInSnapshot(current, entry)),
      onDeleteWorldbook: (id: string): Promise<boolean> =>
        this.saveStudioSnapshot((current: CharacterStudioSnapshot) => deleteWorldbookInSnapshot(current, id)),
      onExportProject: (group: CreationGroup): void => {
        void this.exportProjectPackage(group);
      },
      onImportProject: (groupId: string): void => {
        void this.importProjectOrWorldbookPicker(groupId);
      },
      onToast: (msg: string): void => { this.toast(msg); },
      onClose: (): void => { this.projectStudioSheetVisible = false; },
    })
  }

  @Builder
  private sourcesSheet() {
    NativeSourcesPanel({
      sources: this.panelSources, title: this.label('搜索结果', 'Search results'), locale: this.settings.locale,
      fontScale: this.appFontScale(),
      onClose: () => { this.closeSources(); },
      onOpenLink: (target: string): void => { this.openChatLink(target); },
    })
  }

  @Builder
  private uploadQuotaToast() {
    Column() {
      Row({ space: 7 }) {
        Stack({ alignContent: Alignment.Center }) {
          Text('!').lineHeight(13).fontSize(12).fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.native_chat_error'))
        }
        .width(16).height(16).borderRadius(8).margin({ top: 3 })
        .border({ width: 1.3, color: $r('app.color.native_chat_error') })
        .accessibilityLevel('no').hitTestBehavior(HitTestMode.None)
        Text() {
          Span(this.uploadQuotaText)
          Span(this.label('删除文件', 'Delete files')).fontColor('#679EFE').onClick(() => {
            this.clearUploadQuota();
            void this.openLink(DELETE_FILE_DOCS_URL);
          })
        }
        .fontSize(this.appFontSize(14)).lineHeight(22).fontColor('#F5F5F5').layoutWeight(1)
        .hitTestBehavior(HitTestMode.Transparent)
      }
      .alignItems(VerticalAlign.Top).width('100%').constraintSize({ maxWidth: 480 })
      .padding({ top: 12, bottom: 12, left: 18, right: 18 }).borderRadius(12)
      .backgroundColor($r('app.color.native_chat_toast'))
      .shadow({ radius: 16, offsetY: 4, color: '#1A000000' })
      .hitTestBehavior(HitTestMode.Transparent)
    }
    .width('100%').padding({ top: 40, left: 14, right: 14 })
    .alignItems(HorizontalAlign.Center).hitTestBehavior(HitTestMode.Transparent)
  }

  @Builder
  private attachmentDragMask() {
    Column({ space: 16 }) {
      Image($r('app.media.native_drag_upload')).width(115).height(84).draggable(false)
      Text(this.label('文件拖动到此处即可上传', 'Drop files here to upload'))
        .fontSize(this.appFontSize(20)).lineHeight(28).fontColor($r('app.color.native_chat_primary')).textAlign(TextAlign.Center)
      Text(usesRankAIFileLimit(this.requestConfig()) ?
        this.label('最多 50 个，普通文件每个 50 MiB，图片 64 MiB', 'Up to 50 files, 50 MiB each, images 64 MiB') :
        this.label('最多 50 个，普通文件每个 32 MiB，版式文档和图片 64 MiB',
          'Up to 50 files, 32 MiB each, layout documents and images 64 MiB'))
        .fontSize(this.appFontSize(14)).lineHeight(22).fontColor($r('app.color.native_chat_caption')).textAlign(TextAlign.Center)
    }
    .width('100%').height('100%').justifyContent(FlexAlign.Center)
    .padding({ left: 40, right: 40, bottom: this.viewportWidth * 0.03 })
    .backgroundColor($r('app.color.native_chat_drag_mask')).backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
    .hitTestBehavior(HitTestMode.None)
  }

  @Builder
  private historyDragMask() {
    Column() {
      Text(this.label('单独拖入一个 DeepSeek ZIP 可增量导入历史；混合或多个文件按附件校验',
        'Drop a single DeepSeek ZIP alone to import history; mixed or multiple drops use attachment validation'))
        .fontSize(this.appFontSize(16)).fontWeight(FontWeight.Medium).textAlign(TextAlign.Center)
        .fontColor($r('app.color.native_chat_primary'))
        .padding({ left: 36, right: 36, top: 24, bottom: 24 })
        .backgroundColor($r('app.color.native_chat_surface'))
        .border({ width: 2, style: BorderStyle.Dashed, color: $r('app.color.native_chat_blue') }).borderRadius(16)
    }
    .width('100%').height('100%').justifyContent(FlexAlign.Center).padding({ left: 16, right: 16 })
    .backgroundColor('#73000000').backgroundBlurStyle(BlurStyle.COMPONENT_THIN)
    .hitTestBehavior(HitTestMode.None)
  }

  build() {
    Stack({ alignContent: Alignment.Start }) {
      if (this.drawerProgress() > 0) {
        Column() {
          this.drawer()
        }
        .height('100%')
        .translate({
          x: resolveHarmonyVisualTier(this.settings.visualEffectMode) === 'visual'
            ? (this.drawerProgress() - 1) * 20
            : 0,
        })
      }
      Row() {
        if (this.wide() && this.loaded && this.authenticated() && !this.settings.desktopSidebarCollapsed) {
          this.drawer(true)
        }
        Stack() {
          if (this.loaded && !this.authenticated()) {
            NativeOnboarding({
              locale: this.settings.locale,
              compact: this.compact(), busy: this.authorizing || this.signingOut, view: this.$onboardingView,
              fontScale: this.fontPreferenceScale(),
              initialUrl: this.settings.baseUrl, initialModel: this.settings.model, initialProtocol: this.settings.protocol,
              onAccount: () => { void this.startAuthorization(); },
              onRankChordAuthenticated: (session: NativeRankChordSession, isNewUser: boolean): Promise<void> =>
                this.completeRankChordLogin(session, isNewUser),
              onConnect: (credential: NativeApiCredential): Promise<void> => this.connectKey(credential),
              onHelp: () => { void this.openLink(DEEPSEEK_DOCS_URL); },
              onPlatformKeys: () => { void this.openLink('https://platform.deepseek.com/api_keys'); },
              onOpenLink: (target: string): void => { void this.openLink(target); },
              onToast: (message: string): void => { this.toast(message); },
            })
          } else {
            this.chatPage()
          }
          if (this.drawerProgress() > 0) {
            Column()
              .width('100%')
              .height('100%')
              .backgroundColor('#000000')
              .opacity((this.isDarkEffective() ? 0.34 : 0.14) * this.drawerProgress())
              .onClick(() => { this.setDrawer(false); })
          }
        }
        .height('100%').layoutWeight(1)
        if (this.wide() && this.sourcePanelEntry) {
          Blank().width(this.desktopSourcesWidth()).height('100%')
        }
      }
      .width('100%').height('100%')
      .translate({ x: this.drawerProgress() * this.drawerWidth() })
      .scale(resolveHarmonyVisualTier(this.settings.visualEffectMode) === 'visual'
        ? { x: 1 - this.drawerProgress() * 0.055, y: 1 - this.drawerProgress() * 0.055, centerX: '0%' }
        : { x: 1, y: 1, centerX: '0%' })
      .borderRadius(resolveHarmonyVisualTier(this.settings.visualEffectMode) === 'visual'
        ? 28 * this.drawerProgress() : 0)
      .clip(resolveHarmonyVisualTier(this.settings.visualEffectMode) === 'visual' && this.drawerProgress() > 0.005)
      .border({
        width: { left: this.drawerProgress() > 0.005 ? 0.75 : 0 },
        color: $r('app.color.native_chat_stroke'),
      })
      .accessibilityLevel(this.chatLinkUrl ? 'no-hide-descendants' : 'auto')
      NativeMathRendererHost()
      CollaborationServiceStateDialog({
        onState: (stateCode: number, bufferType: string, buffer: ArrayBuffer): void => {
          this.handleCollaborationMedia(stateCode, bufferType, buffer);
        },
      })
      if (this.legacyWebMigrationPending) {
        NativeLegacyWebMigration({
          onImport: (data: NativeLegacyWebData): Promise<void> => this.applyLegacyWebMigration(data),
          onComplete: (): void => { this.legacyWebMigrationPending = false; },
        })
      }
      if (this.sourcePanelEntry) {
        Column() { this.sourcesSheet() }
        .width(this.wide() ? this.desktopSourcesWidth() : '100%').height('100%')
        .position({ top: 0, right: 0 })
        .backgroundColor($r('app.color.native_chat_bg'))
        .border({ width: { left: this.wide() ? 1 : 0 }, color: $r('app.color.native_chat_stroke') })
        .transition(nativeSideSheetTransition())
        .accessibilityLevel(this.chatLinkUrl ? 'no-hide-descendants' : 'auto')
      }
      if (this.authorizing) {
        this.authorizationPage()
      }
      if (this.imagePreview) {
        Stack({ alignContent: Alignment.TopEnd }) {
          Stack() {
            NativeAvifImage({ uri: this.imagePreview.uri, originalPath: this.imagePreview.originalPath,
              fit: ImageFit.Contain, active: this.visible })
              .scale({ x: this.imagePreviewScale, y: this.imagePreviewScale })
              .translate({ x: this.imagePreviewOffsetX, y: this.imagePreviewOffsetY })
          }
          .width('100%').height('100%').padding({ top: 60, bottom: 76 }).backgroundColor('#F0000000')
          .clip(true)
          .gesture(
            GestureGroup(GestureMode.Parallel,
              PinchGesture({ fingers: 2 })
                .onActionStart(() => {
                  this.imagePreviewPinchStartScale = this.imagePreviewScale;
                })
                .onActionUpdate((event: GestureEvent) => {
                  const next = Math.max(1.0, Math.min(4.0, this.imagePreviewPinchStartScale * event.scale));
                  this.imagePreviewScale = next;
                  this.imagePreviewZoomed = next > 1.05;
                  if (next <= 1.02) {
                    this.imagePreviewOffsetX = 0;
                    this.imagePreviewOffsetY = 0;
                  }
                })
                .onActionEnd(() => {
                  if (this.imagePreviewScale < 1.05) {
                    this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
                      this.resetImagePreviewTransform();
                    });
                  }
                }),
              PanGesture({ fingers: 1 })
                .onActionStart(() => {
                  this.imagePreviewPanStartX = this.imagePreviewOffsetX;
                  this.imagePreviewPanStartY = this.imagePreviewOffsetY;
                })
                .onActionUpdate((event: GestureEvent) => {
                  if (this.imagePreviewScale <= 1.05) {
                    return;
                  }
                  const maxX = Math.max(120, this.viewportWidth * (this.imagePreviewScale - 1) * 0.55);
                  const maxY = Math.max(160, this.viewportHeight * (this.imagePreviewScale - 1) * 0.55);
                  this.imagePreviewOffsetX = Math.max(-maxX, Math.min(maxX, this.imagePreviewPanStartX + event.offsetX));
                  this.imagePreviewOffsetY = Math.max(-maxY, Math.min(maxY, this.imagePreviewPanStartY + event.offsetY));
                }),
              GestureGroup(GestureMode.Exclusive,
                TapGesture({ count: 2 })
                  .onAction(() => {
                    triggerNativeHaptic('light');
                    this.toggleImagePreviewZoom();
                  }),
                TapGesture({ count: 1 })
                  .onAction(() => {
                    if (this.imagePreviewScale <= 1.05) {
                      this.closeImagePreview();
                    }
                  })
              )
            )
          )
          Row() {
            this.iconButton($r('app.media.native_close'), this.label('关闭图片', "Close image"), () => {
              triggerNativeHaptic('light');
              this.closeImagePreview();
            }, 42, 22, Color.White, '#660F1115')
          }
          .padding(14)
          Row({ space: 12 }) {
            Button(this.imagePreviewZoomed
              ? this.label(`适应屏幕 (${this.imagePreviewScale.toFixed(1)}×)`, `Fit (${this.imagePreviewScale.toFixed(1)}×)`)
              : this.label('放大查看', 'Zoom in'),
              { type: ButtonType.Capsule })
              .height(38).padding({ left: 16, right: 16 }).fontSize(this.appFontSize(14)).fontColor(Color.White)
              .backgroundColor('#7A1A1D24').border({ width: 0.75, color: '#33FFFFFF' })
              .clickEffect(NATIVE_PILL_CLICK_EFFECT)
              .onClick(() => {
                triggerNativeHaptic('selection');
                this.toggleImagePreviewZoom();
              })
            Button(this.label('关闭', 'Close'), { type: ButtonType.Capsule })
              .height(38).padding({ left: 16, right: 16 }).fontSize(this.appFontSize(14)).fontColor(Color.White)
              .backgroundColor('#7A1A1D24').border({ width: 0.75, color: '#33FFFFFF' })
              .clickEffect(NATIVE_PILL_CLICK_EFFECT)
              .onClick(() => {
                triggerNativeHaptic('light');
                this.closeImagePreview();
              })
          }
          .position({ x: 0, y: '100%' }).markAnchor({ x: 0, y: '100%' })
          .width('100%').justifyContent(FlexAlign.Center).padding({ bottom: 26 })
          .hitTestBehavior(HitTestMode.Transparent)
        }
        .width('100%').height('100%')
      }
      if (this.shareImportVisible) {
        Stack({ alignContent: Alignment.Center }) {
          Column().width('100%').height('100%').backgroundColor('#66000000')
            .onClick(() => { this.closeShareImport(); })
          this.shareImportDialog()
        }
        .width('100%').height('100%')
      }
      if (this.rcProfileVisible && this.rcSession) {
        Stack({ alignContent: Alignment.Center }) {
          Column().width('100%').height('100%').backgroundColor('#66000000')
            .onClick(() => { if (!this.rcProfileSaving) this.rcProfileVisible = false; })
          Column({ space: 14 }) {
            Row() {
              Text(this.label('编辑个人资料', 'Edit Profile'))
                .fontSize(this.appFontSize(16)).fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.native_chat_primary')).layoutWeight(1)
              Button(this.label('关闭', 'Close'), { buttonStyle: ButtonStyleMode.TEXTUAL })
                .fontSize(this.appFontSize(14)).fontColor($r('app.color.native_chat_secondary'))
                .enabled(!this.rcProfileSaving)
                .onClick(() => { this.rcProfileVisible = false; })
            }
            .width('100%')

            Row({ space: 12 }) {
              Image(this.rankChordAvatarSource())
                .alt($r('app.media.native_welcome_logo'))
                .width(52).height(52).borderRadius(26).objectFit(ImageFit.Cover).draggable(false)
              Column({ space: 4 }) {
                Text(this.rcSession.user.primaryEmail || this.rcSession.user.username)
                  .fontSize(this.appFontSize(13)).fontColor($r('app.color.native_chat_secondary'))
                  .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                Button(this.label('更换头像（≤2MB）', 'Change Avatar (<=2MB)'), { type: ButtonType.Capsule })
                  .height(30).padding({ left: 12, right: 12 })
                  .fontSize(this.appFontSize(12)).fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.native_chat_blue_text'))
                  .backgroundColor($r('app.color.native_chat_selected'))
                  .enabled(!this.rcProfileSaving)
                  .clickEffect(NATIVE_PILL_CLICK_EFFECT)
                  .onClick(() => {
                    triggerNativeHaptic('light');
                    void this.pickAndUploadRankChordAvatar();
                  })
              }
              .layoutWeight(1).alignItems(HorizontalAlign.Start)
            }
            .width('100%')

            Column({ space: 6 }) {
              Text(this.label('昵称', 'Nickname'))
                .width('100%').fontSize(this.appFontSize(13)).fontColor($r('app.color.native_chat_secondary'))
              TextInput({ text: this.rcProfileNickname, placeholder: this.label('请输入昵称', 'Enter nickname') })
                .width('100%').height(42).borderRadius(12)
                .fontSize(this.appFontSize(14))
                .fontColor($r('app.color.native_chat_primary'))
                .backgroundColor($r('app.color.native_chat_field'))
                .enabled(!this.rcProfileSaving)
                .onChange((val: string) => { this.rcProfileNickname = val; })
            }
            .width('100%')

            Row({ space: 10 }) {
              Button(this.label('网页账号中心', 'Account Center'), { type: ButtonType.Capsule })
                .layoutWeight(1).height(40).fontSize(this.appFontSize(13))
                .fontColor($r('app.color.native_chat_primary'))
                .backgroundColor($r('app.color.native_chat_field'))
                .enabled(!this.rcProfileSaving)
                .clickEffect(NATIVE_PILL_CLICK_EFFECT)
                .onClick(() => {
                  this.rcProfileVisible = false;
                  void this.openLink(RANKCHORD_ACCOUNT_ORIGIN);
                })
              Button(this.rcProfileSaving ? this.label('保存中…', 'Saving…') : this.label('保存', 'Save'),
                { type: ButtonType.Capsule })
                .layoutWeight(1).height(40).fontSize(this.appFontSize(14)).fontWeight(FontWeight.Medium)
                .fontColor(Color.White).backgroundColor($r('app.color.native_chat_blue'))
                .enabled(!this.rcProfileSaving && this.rcProfileNickname.trim().length > 0)
                .clickEffect(NATIVE_PILL_CLICK_EFFECT)
                .onClick(() => {
                  triggerNativeHaptic('light');
                  void this.saveRankChordNickname();
                })
            }
            .width('100%')
          }
          .width('90%').constraintSize({ maxWidth: 400 }).padding(18).borderRadius(20)
          .backgroundColor($r('app.color.native_chat_bg'))
        }
        .width('100%').height('100%')
      }
      if (this.rcLoginVisible) {
        Stack({ alignContent: Alignment.Center }) {
          Column().width('100%').height('100%').backgroundColor('#66000000')
            .onClick(() => { this.rcLoginVisible = false; })
          Column({ space: 14 }) {
            Row() {
              Text(this.label('登录或注册 RankChord 账号', 'Sign in to RankChord Account'))
                .fontSize(this.appFontSize(16)).fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.native_chat_primary')).layoutWeight(1)
              Button(this.label('关闭', 'Close'), { buttonStyle: ButtonStyleMode.TEXTUAL })
                .fontSize(this.appFontSize(14)).fontColor($r('app.color.native_chat_secondary'))
                .onClick(() => { this.rcLoginVisible = false; })
            }
            .width('100%')
            NativeRankChordLoginForm({
              locale: this.settings.locale,
              compact: this.compact(),
              fontScale: this.fontPreferenceScale(),
              onAuthenticated: (session: NativeRankChordSession, isNewUser: boolean): Promise<void> =>
                this.completeRankChordLogin(session, isNewUser),
              onOpenLink: (target: string): void => { void this.openLink(target); },
              onToast: (message: string): void => { this.toast(message); },
            })
          }
          .width('90%').constraintSize({ maxWidth: 400 }).padding(18).borderRadius(20)
          .backgroundColor($r('app.color.native_chat_bg'))
        }
        .width('100%').height('100%')
      }
      if (this.incomingChoice) {
        Stack({ alignContent: Alignment.Center }) {
          Column().width('100%').height('100%').backgroundColor('#66000000')
            .onClick(() => { this.incomingChoice = null; })
          this.incomingChoiceDialog()
        }
        .width('100%').height('100%')
      }
      if (this.migrationPromptVisible) {
        Stack({ alignContent: Alignment.Center }) {
          Column().width('100%').height('100%').backgroundColor('#66000000').onClick(() => {
            if (!this.backupBusy) this.dismissMigrationPrompt();
          })
          NativeMigrationPrompt({
            locale: this.settings.locale, compact: this.compact() || this.viewportHeight < 500,
            fontScale: this.appFontScale(), importing: this.backupBusy,
            onMigrate: () => { this.dismissMigrationPrompt(false); void this.openHistoryMigration(); },
            onImport: () => { void this.importChatHistory(true); },
            onDismiss: () => { this.dismissMigrationPrompt(); },
          })
        }
        .width('100%').height('100%')
      }
      if (this.uploadQuotaText) {
        this.uploadQuotaToast()
      }
      if (this.fileDropHint && this.canReceiveFileDrop()) {
        if (this.fileDropHint === 'history') {
          this.historyDragMask()
        } else {
          this.attachmentDragMask()
        }
      }
      if (this.chatLinkUrl) {
        NativeLinkBrowser({
          target: this.chatLinkUrl, controller: this.chatLinkController, locale: this.settings.locale,
          onClose: () => { this.chatLinkUrl = ''; },
          onOpenExternal: (target: string): void => { void this.openLink(target); },
        })
      }
    }
    .width('100%').height('100%').backgroundColor($r('app.color.native_chat_sidebar')).clip(true)
    .allowDrop(NATIVE_ATTACHMENT_DROP_TYPES)
    .onDragEnter((event: DragEvent) => { this.trackAttachmentDrag(event); })
    .onDragMove((event: DragEvent) => { this.trackAttachmentDrag(event); })
    .onDragLeave(() => { this.fileDropHint = null; })
    .onDrop((event: DragEvent) => { this.dropAttachments(event); })
    .onAreaChange((_old: Area, area: Area): void => {
      const width = Number(area.width);
      const height = Number(area.height);
      const resized = width !== this.viewportWidth || height !== this.viewportHeight;
      this.viewportWidth = width;
      this.viewportHeight = height;
      if (resized && !this.wide()) this.dismissComposerTooltip();
      if (resized && this.updateNotice) this.presentUpdate(this.updateNotice.update);
      if (resized && this.deleteNotice) {
        this.refreshDeleteNotice(this.deleteNotice.mode, this.deleteNotice.count, this.deleteNotice.busy);
      }
      if (resized && this.migrationChoice) this.resizeMigrationChoice();
      if (this.wide() && (this.drawerOpen || this.drawerDrag !== 0)) {
        this.drawerOpen = false;
        this.drawerDrag = 0;
      }
    })
    // Leave horizontal drags on scrollable message content to the child first.
    .onTouch((event: TouchEvent) => {
      if (event.type === TouchType.Down && event.touches.length === 1) this.drawerTouchDownAt = event.timestamp;
    })
    .gesture(
      PanGesture({ direction: PanDirection.Horizontal, distance: 12 })
        .onActionStart((event: GestureEvent) => { this.startDrawerPan(event); })
        .onActionUpdate((event: GestureEvent) => {
          if (this.drawerPanStartedAt !== undefined && this.canPanDrawer()) {
            const w = this.drawerWidth();
            this.drawerDrag = this.drawerOpen
              ? Math.max(-w, Math.min(0, event.offsetX))
              : Math.max(0, Math.min(w, event.offsetX));
          }
        })
        .onActionEnd((event: GestureEvent) => { this.finishDrawerPan(event); })
        .onActionCancel(() => { this.finishDrawerPan(); })
    )
  }
}
