import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'agents/agent.dart';
import 'agents/memory.dart';
import 'agents/memory_files.dart';
import 'agents/skills.dart';
import 'agents/toolkit.dart';
import 'mcp/mcp.dart';
import 'catalog/catalog.dart';
import 'catalog/model_info.dart';
import 'core/cancel.dart';
import 'core/errors.dart';
import 'core/media.dart';
import 'core/messages.dart';
import 'core/models.dart';
import 'core/tools.dart';
import 'core/usage.dart';
import 'device/device_speech.dart';
import 'device/dictation.dart';
import 'flutter/audio.dart';
import 'generate/generate_media.dart' as media;
import 'generate/generate_object.dart' as obj;
import 'generate/generate_text.dart' as gen;
import 'keys/key_store.dart';
import 'core/http.dart';
import 'core/middleware.dart';
import 'core/proxy.dart';
import 'core/realtime.dart';
import 'flutter/realtime_voice.dart';
import 'providers/assemblyai.dart';
import 'providers/azure.dart';
import 'providers/bedrock.dart';
import 'providers/cartesia.dart';
import 'providers/cerebras.dart';
import 'providers/cohere.dart';
import 'providers/deepgram.dart';
import 'providers/deepseek.dart';
import 'providers/fal.dart';
import 'providers/fireworks.dart';
import 'providers/mistral.dart';
import 'providers/ollama.dart';
import 'providers/perplexity.dart';
import 'providers/replicate.dart';
import 'providers/together.dart';
import 'providers/vertex.dart';
import 'providers/voyage.dart';
import 'providers/xai.dart';
import 'providers/addis_ai.dart';
import 'providers/anthropic.dart';
import 'providers/elevenlabs.dart';
import 'providers/google.dart';
import 'providers/groq.dart';
import 'providers/lm_studio.dart';
import 'providers/openai.dart';
import 'providers/openai_compatible.dart';
import 'providers/opencode.dart';
import 'providers/openrouter.dart';
import 'providers/provider.dart';
import 'providers/vercel_gateway.dart';
import 'toolkits/browser.dart';
import 'toolkits/cloudflare.dart';
import 'toolkits/composio.dart';
import 'toolkits/device_sandbox.dart';
import 'toolkits/e2b.dart';
import 'toolkits/exa.dart';
import 'toolkits/jev.dart';
import 'toolkits/vapi.dart';

/// The one object you need. Holds your keys and providers, and does
/// everything with a model id string like `google:gemini-2.5-flash`.
///
/// ```dart
/// final ai = OmniAI(gatewayKey: 'vck_…', googleKey: 'AIza…', anthropicKey: 'sk-ant-…');
/// print(await ai.generateText(model: 'google:gemini-2.5-flash', prompt: 'Hi!'));
///
/// await for (final words in ai.streamText(prompt: 'Tell a story').textStream) {
///   stdout.write(words);
/// }
/// ```
///
/// Model ids are `provider:model`. Providers: `gateway` (Vercel AI
/// Gateway, the default when there is no prefix), `openai`, `anthropic`,
/// `groq`, `google`, `openrouter`, `opencode`, `xai`, `deepseek`, `mistral`,
/// `together`, `fireworks`, `cerebras`, `perplexity`, `cohere`, `voyage`,
/// `azure`, `bedrock`, `vertex`, `lmstudio`, `ollama`, `elevenlabs`,
/// `deepgram`, `assemblyai`, `cartesia`, `fal`, `replicate`, `addis`, and any
/// you [register].
///
/// With [proxy], every request goes through your own server, which adds
/// the keys, so none ship in the app. Failed requests (429, 5xx, dropped
/// connections) are retried with backoff; [retry] changes how.
class OmniAI extends ChangeNotifier {
  OmniAI({
    String? gatewayKey,
    String? openAIKey,
    String? anthropicKey,
    String? groqKey,
    String? googleKey,
    String? openRouterKey,
    String? openCodeKey,
    String? xaiKey,
    String? deepSeekKey,
    String? mistralKey,
    String? togetherKey,
    String? fireworksKey,
    String? cerebrasKey,
    String? perplexityKey,
    String? cohereKey,
    String? voyageKey,
    String? azureKey,
    String? azureEndpoint,
    String? bedrockKey,
    String? bedrockRegion,
    String? vertexKey,
    String? vertexProject,
    String? elevenLabsKey,
    String? deepgramKey,
    String? assemblyAIKey,
    String? cartesiaKey,
    String? falKey,
    String? replicateKey,
    String? addisKey,
    String? lmStudioUrl,
    String? ollamaUrl,
    String? exaKey,
    String? e2bKey,
    String? composioKey,
    String composioUserId = 'default',
    String? cloudflareToken,
    String? jevKey,
    String? vapiKey,
    this.defaultProvider = 'gateway',
    KeyStore? keyStore,
    bool loadSavedKeys = true,
    String? appName,
    String? appUrl,
    this.proxy,
    RetryPolicy? retry,
    List<LanguageModelMiddleware> middleware = const [],
    http.Client? httpClient,
  }) : keyStore = keyStore ?? SecureKeyStore() {
    if (retry != null) AiHttp.defaultRetry = retry;
    this.middleware.addAll(middleware);
    final c = proxy == null ? httpClient : proxy!.client(httpClient);
    gateway = VercelGatewayProvider(apiKey: gatewayKey, appName: appName, appUrl: appUrl, httpClient: c);
    openAI = OpenAIProvider(apiKey: openAIKey, httpClient: c);
    anthropic = AnthropicProvider(apiKey: anthropicKey, httpClient: c);
    groq = GroqProvider(apiKey: groqKey, httpClient: c);
    google = GoogleProvider(apiKey: googleKey, httpClient: c);
    openRouter = OpenRouterProvider(apiKey: openRouterKey, appName: appName, appUrl: appUrl, httpClient: c);
    openCode = OpenCodeProvider(apiKey: openCodeKey, httpClient: c);
    xai = XaiProvider(apiKey: xaiKey, httpClient: c);
    deepSeek = DeepSeekProvider(apiKey: deepSeekKey, httpClient: c);
    mistral = MistralProvider(apiKey: mistralKey, httpClient: c);
    together = TogetherProvider(apiKey: togetherKey, httpClient: c);
    fireworks = FireworksProvider(apiKey: fireworksKey, httpClient: c);
    cerebras = CerebrasProvider(apiKey: cerebrasKey, httpClient: c);
    perplexity = PerplexityProvider(apiKey: perplexityKey, httpClient: c);
    cohere = CohereProvider(apiKey: cohereKey, httpClient: c);
    voyage = VoyageProvider(apiKey: voyageKey, httpClient: c);
    azure = AzureOpenAIProvider(apiKey: azureKey, endpoint: azureEndpoint ?? '', httpClient: c);
    bedrock = BedrockProvider(apiKey: bedrockKey, region: bedrockRegion ?? 'us-east-1', httpClient: c);
    vertex = VertexProvider(apiKey: vertexKey, project: vertexProject ?? '', httpClient: c);
    lmStudio = LmStudioProvider(serverUrl: lmStudioUrl ?? 'http://localhost:1234', httpClient: httpClient);
    ollama = OllamaProvider(serverUrl: ollamaUrl ?? OllamaProvider.defaultServerUrl, httpClient: httpClient);
    elevenLabs = ElevenLabsProvider(apiKey: elevenLabsKey, httpClient: c);
    deepgram = DeepgramProvider(apiKey: deepgramKey, httpClient: c);
    assemblyAI = AssemblyAIProvider(apiKey: assemblyAIKey, httpClient: c);
    cartesia = CartesiaProvider(apiKey: cartesiaKey, httpClient: c);
    fal = FalProvider(apiKey: falKey, httpClient: c);
    replicate = ReplicateProvider(apiKey: replicateKey, httpClient: c);
    addis = AddisAiProvider(apiKey: addisKey, httpClient: c);
    for (final p in builtInProviders) {
      _providers[p.id] = p;
    }
    if (proxy != null) {
      for (final p in builtInProviders) {
        if (p is HasApiKey && p.needsApiKey && (proxy!.providers?.contains(p.id) ?? true)) {
          final k = p as HasApiKey;
          if (k.apiKey?.trim().isEmpty ?? true) k.apiKey = AiProxy.placeholderKey;
        }
      }
    }
    exa = ExaToolkit(apiKey: exaKey, httpClient: c);
    e2b = E2BToolkit(apiKey: e2bKey, httpClient: c);
    composio = ComposioToolkit(apiKey: composioKey, userId: composioUserId, httpClient: c);
    cloudflare = CloudflareToolkit(token: cloudflareToken, httpClient: c);
    jev = JevToolkit(apiKey: jevKey, httpClient: c);
    vapi = VapiToolkit(apiKey: vapiKey, httpClient: c);
    skills = SkillRegistry(httpClient: httpClient);
    mcp = McpRegistry(httpClient: httpClient, store: this.keyStore);
    for (final t in [exa, e2b, composio, cloudflare, jev, vapi, memory, memoryFiles, deviceSandbox, browser]) {
      _toolkits[t.id] = t;
    }
    _given = {
      if (gatewayKey != null) 'gateway',
      if (openAIKey != null) 'openai',
      if (anthropicKey != null) 'anthropic',
      if (groqKey != null) 'groq',
      if (googleKey != null) 'google',
      if (openRouterKey != null) 'openrouter',
      if (openCodeKey != null) 'opencode',
      if (xaiKey != null) 'xai',
      if (deepSeekKey != null) 'deepseek',
      if (mistralKey != null) 'mistral',
      if (togetherKey != null) 'together',
      if (fireworksKey != null) 'fireworks',
      if (cerebrasKey != null) 'cerebras',
      if (perplexityKey != null) 'perplexity',
      if (cohereKey != null) 'cohere',
      if (voyageKey != null) 'voyage',
      if (azureKey != null) 'azure',
      if (bedrockKey != null) 'bedrock',
      if (vertexKey != null) 'vertex',
      if (elevenLabsKey != null) 'elevenlabs',
      if (deepgramKey != null) 'deepgram',
      if (assemblyAIKey != null) 'assemblyai',
      if (cartesiaKey != null) 'cartesia',
      if (falKey != null) 'fal',
      if (replicateKey != null) 'replicate',
      if (addisKey != null) 'addis',
      if (lmStudioUrl != null) 'url.lmstudio',
      if (ollamaUrl != null) 'url.ollama',
      if (azureEndpoint != null) 'url.azure',
      if (bedrockRegion != null) 'url.bedrock',
      if (vertexProject != null) 'url.vertex',
      if (exaKey != null) 'exa',
      if (e2bKey != null) 'e2b',
      if (composioKey != null) 'composio',
      if (cloudflareToken != null) 'cloudflare',
      if (jevKey != null) 'jev',
      if (vapiKey != null) 'vapi',
    };
    if (loadSavedKeys) _keysLoaded = loadKeys();
  }

  static OmniAI? _instance;

  /// A shared instance. Set it up once with [OmniAI.configure].
  static OmniAI get instance => _instance ??= OmniAI();

  /// Creates the shared [instance]. Takes the same settings as [OmniAI.new].
  static OmniAI configure({
    String? gatewayKey,
    String? openAIKey,
    String? anthropicKey,
    String? groqKey,
    String? googleKey,
    String? openRouterKey,
    String? openCodeKey,
    String? xaiKey,
    String? deepSeekKey,
    String? mistralKey,
    String? togetherKey,
    String? fireworksKey,
    String? cerebrasKey,
    String? perplexityKey,
    String? cohereKey,
    String? voyageKey,
    String? azureKey,
    String? azureEndpoint,
    String? bedrockKey,
    String? bedrockRegion,
    String? vertexKey,
    String? vertexProject,
    String? elevenLabsKey,
    String? deepgramKey,
    String? assemblyAIKey,
    String? cartesiaKey,
    String? falKey,
    String? replicateKey,
    String? addisKey,
    String? lmStudioUrl,
    String? ollamaUrl,
    String? exaKey,
    String? e2bKey,
    String? composioKey,
    String composioUserId = 'default',
    String? cloudflareToken,
    String? jevKey,
    String? vapiKey,
    String defaultProvider = 'gateway',
    KeyStore? keyStore,
    bool loadSavedKeys = true,
    String? appName,
    String? appUrl,
    AiProxy? proxy,
    RetryPolicy? retry,
    List<LanguageModelMiddleware> middleware = const [],
  }) =>
      _instance = OmniAI(
        gatewayKey: gatewayKey,
        openAIKey: openAIKey,
        anthropicKey: anthropicKey,
        groqKey: groqKey,
        googleKey: googleKey,
        openRouterKey: openRouterKey,
        openCodeKey: openCodeKey,
        xaiKey: xaiKey,
        deepSeekKey: deepSeekKey,
        mistralKey: mistralKey,
        togetherKey: togetherKey,
        fireworksKey: fireworksKey,
        cerebrasKey: cerebrasKey,
        perplexityKey: perplexityKey,
        cohereKey: cohereKey,
        voyageKey: voyageKey,
        azureKey: azureKey,
        azureEndpoint: azureEndpoint,
        bedrockKey: bedrockKey,
        bedrockRegion: bedrockRegion,
        vertexKey: vertexKey,
        vertexProject: vertexProject,
        elevenLabsKey: elevenLabsKey,
        deepgramKey: deepgramKey,
        assemblyAIKey: assemblyAIKey,
        cartesiaKey: cartesiaKey,
        falKey: falKey,
        replicateKey: replicateKey,
        addisKey: addisKey,
        lmStudioUrl: lmStudioUrl,
        ollamaUrl: ollamaUrl,
        exaKey: exaKey,
        e2bKey: e2bKey,
        composioKey: composioKey,
        composioUserId: composioUserId,
        cloudflareToken: cloudflareToken,
        jevKey: jevKey,
        vapiKey: vapiKey,
        defaultProvider: defaultProvider,
        keyStore: keyStore,
        loadSavedKeys: loadSavedKeys,
        appName: appName,
        appUrl: appUrl,
        proxy: proxy,
        retry: retry,
        middleware: middleware,
      );

  /// Your server, when keys stay off the device. See [AiProxy].
  final AiProxy? proxy;

  /// Runs around every language-model call, in order (the first is
  /// outermost): logging, [usage] tracking, caching, default settings.
  ///
  /// ```dart
  /// ai.middleware.addAll([ai.usage, LoggingMiddleware()]);
  /// ```
  final middleware = <LanguageModelMiddleware>[];

  /// Tokens and spend across every call, once added to [middleware].
  /// Calls whose provider reports no cost are priced from the catalog.
  late final UsageTracker usage = UsageTracker(price: estimateCost);

  late final VercelGatewayProvider gateway;

  /// OpenAI with your own key: chat (Responses API), images, speech,
  /// transcription, embeddings, realtime voice, files and batches.
  late final OpenAIProvider openAI;

  /// Anthropic's Claude models with your own key; files and batches too.
  late final AnthropicProvider anthropic;

  /// Groq with your own key: fast open models, Whisper and Orpheus speech.
  late final GroqProvider groq;

  /// Gemini, Imagen, Veo and Gemini Live (realtime voice).
  late final GoogleProvider google;
  late final OpenRouterProvider openRouter;
  late final OpenCodeProvider openCode;

  /// xAI's Grok models.
  late final XaiProvider xai;

  /// DeepSeek chat and reasoner.
  late final DeepSeekProvider deepSeek;

  /// Mistral: chat, embeddings, OCR and Voxtral transcription.
  late final MistralProvider mistral;

  /// Together AI: open models, images, embeddings, reranking.
  late final TogetherProvider together;
  late final FireworksProvider fireworks;
  late final CerebrasProvider cerebras;

  /// Perplexity Sonar: answers with web search and citations.
  late final PerplexityProvider perplexity;

  /// Cohere: Command, Embed and Rerank.
  late final CohereProvider cohere;

  /// Voyage AI: embeddings and reranking.
  late final VoyageProvider voyage;

  /// Azure OpenAI deployments.
  late final AzureOpenAIProvider azure;

  /// Amazon Bedrock (Converse API).
  late final BedrockProvider bedrock;

  /// Gemini on Google Cloud Vertex AI.
  late final VertexProvider vertex;
  late final LmStudioProvider lmStudio;

  /// Ollama on this computer or your network.
  late final OllamaProvider ollama;
  late final ElevenLabsProvider elevenLabs;

  /// Deepgram: Nova transcription and Aura speech.
  late final DeepgramProvider deepgram;

  /// AssemblyAI transcription.
  late final AssemblyAIProvider assemblyAI;

  /// Cartesia: Sonic speech and Ink transcription.
  late final CartesiaProvider cartesia;

  /// fal: open image, video and speech models.
  late final FalProvider fal;

  /// Replicate: open image and video models.
  late final ReplicateProvider replicate;
  late final AddisAiProvider addis;

  /// The providers that come with the package, in settings order.
  List<AiProvider> get builtInProviders => [
        gateway, openAI, anthropic, google, groq, xai, deepSeek, mistral, openRouter, openCode, //
        together, fireworks, cerebras, perplexity, cohere, voyage, azure, bedrock, vertex,
        lmStudio, ollama, elevenLabs, deepgram, assemblyAI, cartesia, fal, replicate, addis,
      ];

  /// Web search for agents.
  late final ExaToolkit exa;

  /// A cloud code sandbox for agents.
  late final E2BToolkit e2b;

  /// Your users' apps (Gmail, Slack, GitHub…) for agents.
  late final ComposioToolkit composio;

  /// Cloudflare (DNS, Workers, KV, R2, browser) for agents.
  late final CloudflareToolkit cloudflare;

  /// TypeSafe Jev: typed decisions (noul / choice / score / box).
  late final JevToolkit jev;

  /// Phone calls made by a Vapi voice agent (call, follow, steer, recap).
  late final VapiToolkit vapi;

  /// Install, list and use Agent Skills (`SKILL.md`).
  late final SkillRegistry skills;

  /// Install, list and use MCP servers.
  late final McpRegistry mcp;

  /// Long-term memory (teleai-style `remember` / `update_memory` /
  /// `forget_memory` / `list_memories`), on the device. Set
  /// `ai.memory.scope` to your user's id.
  final memory = AgentMemory();

  /// A `memory` tool in the format of Claude's native memory tool (files
  /// under /memories), on the device.
  final memoryFiles = MemoryFilesToolkit();

  /// Runs Python or JavaScript on the device, free and offline after the
  /// first Python download (Android, iOS, macOS).
  final deviceSandbox = DeviceSandboxToolkit();

  /// A real browser the AI drives; watch it with
  /// `BrowserView(session: ai.browser.session)` (Android, iOS, macOS).
  final browser = BrowserToolkit();

  /// The basic tools, memory, the on-device sandbox and browser (where
  /// supported), and every toolkit with a key set: what to pass as
  /// `toolkits:` to give a call or chat everything.
  List<Toolkit> get allToolkits => [
        BasicToolkit(),
        ...configuredToolkits.where((t) => t != memoryFiles && t != skills),
        skills,
        mcp.asToolkit(),
      ];

  /// Provider for ids with no `provider:` prefix.
  String defaultProvider;
  final KeyStore keyStore;
  final _providers = <String, AiProvider>{};
  final _toolkits = <String, Toolkit>{};
  late final Set<String> _given;
  Future<void>? _keysLoaded;

  /// Your preferred model for each job; used when a call has no `model`.
  final defaultModels = <ModelType, String>{};

  /// Every model from your providers, with models.dev details.
  late final ModelCatalog catalog = ModelCatalog(() => providers);

  /// Every registered provider.
  List<AiProvider> get providers => List.unmodifiable(_providers.values);

  AiProvider provider(String id) =>
      _providers[id] ?? (throw UnknownModelException('No provider "$id". Known: ${_providers.keys.join(', ')}'));

  /// Adds a provider (e.g. an [OpenAICompatibleProvider] for Groq or Ollama).
  void register(AiProvider p) {
    _providers[p.id] = p;
    notifyListeners();
  }

  /// Every registered toolkit.
  List<Toolkit> get toolkits => List.unmodifiable(_toolkits.values);

  /// Toolkits with a key set (or needing none).
  List<Toolkit> get configuredToolkits => toolkits.where((t) => t.isConfigured).toList();

  Toolkit toolkit(String id) => _toolkits[id] ?? (throw UnknownModelException('No toolkit "$id". Known: ${_toolkits.keys.join(', ')}'));

  /// Adds a toolkit so its key can be set and saved like the built-in ones.
  void registerToolkit(Toolkit t) {
    _toolkits[t.id] = t;
    notifyListeners();
  }

  /// Every provider and toolkit that takes a key, for settings screens.
  List<KeyedService> get services => [...providers, ...toolkits.where((t) => t.needsApiKey)];

  /// An agent on this [OmniAI]. With no [toolkits] given, it gets
  /// [allToolkits]: the basic tools, memory, and every toolkit you've set a
  /// key for.
  Agent agent({
    String name = 'assistant',
    String? description,
    String instructions = 'You are a helpful assistant.',
    String? model,
    List<Tool> tools = const [],
    List<Tool> Function()? moreTools,
    List<Toolkit>? toolkits,
    List<Skill> skills = const [],
    bool useInstalledSkills = true,
    AgentMemory? memory,
    List<Agent> subagents = const [],
    AgentLimits limits = const AgentLimits(),
    AgentHooks hooks = const AgentHooks(),
    ReasoningEffort? reasoning,
    gen.ToolApproval? onToolApproval,
    AskUser? onAskUser,
    double? temperature,
    Map<String, dynamic> providerOptions = const {},
    bool parallelToolCalls = true,
  }) =>
      Agent(
        ai: this,
        name: name,
        description: description,
        instructions: instructions,
        model: model,
        tools: tools,
        moreTools: moreTools,
        toolkits: toolkits ?? allToolkits,
        skills: skills,
        useInstalledSkills: useInstalledSkills,
        memory: memory,
        subagents: subagents,
        limits: limits,
        hooks: hooks,
        reasoning: reasoning,
        onToolApproval: onToolApproval,
        onAskUser: onAskUser,
        temperature: temperature,
        providerOptions: providerOptions,
        parallelToolCalls: parallelToolCalls,
      );

  /// TypeSafe Jev: typed questions about [state]. Same contract as the
  /// AI SDK `experimental_decide` / `experimental_evaluate`.
  Future<JevDecision> decide({
    required Object state,
    required Map<String, JevQuestion> questions,
    String model = 'jev-latest',
    Map<String, JevImage> images = const {},
    bool longContext = false,
    bool multipart = false,
    String? idempotencyKey,
    CancelToken? cancelToken,
  }) =>
      jev.client.decide(
        state: state,
        questions: questions,
        model: model,
        images: images,
        longContext: longContext,
        multipart: multipart,
        idempotencyKey: idempotencyKey,
        cancelToken: cancelToken,
      );

  // ---------------------------------------------------------------- keys

  /// Waits for saved keys to load (they load on creation).
  Future<void> get ready => _keysLoaded ?? Future.value();

  /// Reads saved keys into providers that weren't given one in code.
  Future<void> loadKeys() async {
    for (final p in providers) {
      if (p is HasApiKey && !_given.contains(p.id)) {
        final k = await keyStore.read('key.${p.id}');
        if (k != null && k.isNotEmpty) (p as HasApiKey).apiKey = k;
      }
      if (p is HasEndpoint && !_given.contains('url.${p.id}')) {
        final url = await keyStore.read('url.${p.id}');
        if (url != null && url.isNotEmpty) (p as HasEndpoint).endpoint = url;
      }
    }
    for (final t in toolkits) {
      if (_given.contains(t.id)) continue;
      final k = await keyStore.read('key.${t.id}');
      if (k != null && k.isNotEmpty) _setRaw(t.id, k);
    }
    final account = await keyStore.read('cloudflare.account');
    if (account != null && account.isNotEmpty) cloudflare.client.accountId = account;
    final r2 = await keyStore.read('cloudflare.r2');
    final f = r2?.split('\n') ?? const [];
    if (f.length == 3) cloudflare.client.r2 = R2Credentials(accountId: f[0], accessKeyId: f[1], secretAccessKey: f[2]);
    await skills.load();
    await mcp.load();
    notifyListeners();
  }

  /// Whether [providerId]'s "key" is really an address: a local server
  /// (`lmstudio`, `ollama`) that takes none.
  bool _keyIsEndpoint(Object? p) => p is AiProvider && !p.needsApiKey && p is HasEndpoint;

  /// The key set for [providerId], or null. For `lmstudio` and `ollama`,
  /// the server address.
  String? apiKey(String providerId) {
    final p = _providers[providerId] ?? _toolkits[providerId];
    if (_keyIsEndpoint(p)) return (p as HasEndpoint).endpoint;
    return switch (p) {
      final ExaToolkit t => t.apiKey,
      final E2BToolkit t => t.apiKey,
      final ComposioToolkit t => t.apiKey,
      final CloudflareToolkit t => t.token,
      final JevToolkit t => t.apiKey,
      final VapiToolkit t => t.apiKey,
      final HasApiKey p => p.apiKey == AiProxy.placeholderKey ? null : p.apiKey,
      _ => null,
    };
  }

  /// Sets (and saves, unless [persist] is false) a provider's API key.
  /// For `lmstudio` and `ollama` pass the server address.
  ///
  /// Setting the key a provider already has does nothing, so it is cheap to
  /// call whenever your own settings change.
  Future<void> setApiKey(String providerId, String? key, {bool persist = true}) async {
    final k = key?.trim();
    if ((apiKey(providerId) ?? '') == (k ?? '')) return;
    _setRaw(providerId, k);
    final asUrl = _keyIsEndpoint(_providers[providerId]);
    if (persist) await keyStore.write(asUrl ? 'url.$providerId' : 'key.$providerId', k);
    _changed();
  }

  /// The address, region or project of a provider that has one
  /// ([HasEndpoint]: `azure`, `bedrock`, `vertex`, `ollama`, `lmstudio`), or
  /// null.
  String? endpoint(String providerId) => switch (_providers[providerId]) {
        final HasEndpoint p => p.endpoint,
        _ => null,
      };

  /// Sets (and saves) a provider's address, region or project: the Azure
  /// resource endpoint, the Bedrock region, the Vertex project.
  Future<void> setEndpoint(String providerId, String? value, {bool persist = true}) async {
    final p = provider(providerId);
    if (p is! HasEndpoint) throw UnsupportedFeatureException('${p.name} has no endpoint to set.', provider: p.id);
    final v = value?.trim() ?? '';
    if ((p as HasEndpoint).endpoint == v) return;
    (p as HasEndpoint).endpoint = v;
    if (persist) await keyStore.write('url.$providerId', v);
    _changed();
  }

  void _changed() {
    // Refresh the catalog only if someone has loaded it, or is loading it
    // (a load that began before this key would otherwise miss its models).
    if (catalog.fetchedAt != null || catalog.isLoading) unawaited(catalog.refresh());
    notifyListeners();
  }

  void _setRaw(String providerId, String? key) {
    final p = _providers[providerId] ?? _toolkits[providerId];
    if (_keyIsEndpoint(p)) {
      (p as HasEndpoint).endpoint = key ?? '';
      return;
    }
    switch (p) {
      case ExaToolkit():
        p.apiKey = key;
      case E2BToolkit():
        p.apiKey = key;
      case ComposioToolkit():
        p.apiKey = key;
      case CloudflareToolkit():
        p.token = key;
      case JevToolkit():
        p.apiKey = key;
      case VapiToolkit():
        p.apiKey = key;
      case final HasApiKey h:
        h.apiKey = (key == null || key.isEmpty) && proxy != null && (proxy!.providers?.contains(providerId) ?? true)
            ? AiProxy.placeholderKey
            : key;
      case null:
        throw UnknownModelException('No provider "$providerId".');
      case AiProvider():
        throw UnsupportedFeatureException('${p.name} takes no API key.');
      default:
        throw UnsupportedFeatureException('$providerId takes no API key.');
    }
  }

  /// Checks a provider's or toolkit's key. Null means it works.
  ///
  /// With [key], checks that key instead of the one set, without setting
  /// it: for a settings field, before saving what was typed.
  Future<String?> verifyKey(String providerId, {String? key}) async {
    if (key != null) {
      final probe = OmniAI(keyStore: MemoryKeyStore(), loadSavedKeys: false, proxy: proxy);
      try {
        final ep = endpoint(providerId);
        if (ep != null && !_keyIsEndpoint(_providers[providerId])) await probe.setEndpoint(providerId, ep, persist: false);
        await probe.setApiKey(providerId, key, persist: false);
        return await probe.verifyKey(providerId);
      } finally {
        probe.dispose();
      }
    }
    return _providers.containsKey(providerId) ? provider(providerId).verify() : toolkit(providerId).verify();
  }

  /// Sets (and saves) Cloudflare's account id and, optionally, R2 keys for
  /// the R2 file tools.
  Future<void> setCloudflareAccount({String? accountId, R2Credentials? r2}) async {
    if (accountId != null) {
      cloudflare.client.accountId = accountId;
      await keyStore.write('cloudflare.account', accountId);
    }
    if (r2 != null) {
      cloudflare.client.r2 = r2;
      await keyStore.write('cloudflare.r2', [r2.accountId, r2.accessKeyId, r2.secretAccessKey].join('\n'));
    }
    notifyListeners();
  }

  /// Money left on a provider account: `gateway` (Vercel AI Gateway),
  /// `deepseek`, or `openrouter` (account credits, or the key's own limit when the key
  /// may not read them; see [ProviderCredits.source]).
  ///
  /// ```dart
  /// final c = await ai.credits('openrouter');
  /// print(c); // openrouter: $12.40 left
  /// ```
  Future<ProviderCredits> credits(String providerId) async {
    await ready;
    return switch (provider(providerId)) {
      final VercelGatewayProvider p => ProviderCredits.fromJson(p.id, {...await p.credits(), 'source': 'account'}),
      final OpenRouterProvider p => ProviderCredits.fromJson(p.id, await p.credits()),
      final DeepSeekProvider p => ProviderCredits.fromJson(p.id, await p.balance()),
      final p => throw UnsupportedFeatureException('${p.name} has no credits endpoint.', provider: p.id),
    };
  }

  /// Providers with a key (or address) set.
  List<AiProvider> get configuredProviders => providers.where((p) => p.isConfigured).toList();

  // ------------------------------------------------------------- models

  ({AiProvider provider, String modelId}) _resolve(String? ref, ModelType type) {
    ref ??= defaultModels[type];
    if (ref == null) {
      final p = [_providers[defaultProvider], ...configuredProviders]
          .whereType<AiProvider>()
          .where((p) => p.isConfigured && p.defaultModels.containsKey(type))
          .firstOrNull;
      if (p == null) throw UnknownModelException('No ${type.label.toLowerCase()} model given and no provider with a default is set up.');
      return (provider: p, modelId: p.defaultModels[type]!);
    }
    final r = parseModelRef(ref, providers: _providers.keys.toSet(), defaultProvider: defaultProvider);
    return (provider: provider(r.provider), modelId: r.modelId);
  }

  /// A typed model from an id, for the top-level functions.
  LanguageModel languageModel([String? id]) {
    final r = _resolve(id, ModelType.text);
    return wrapLanguageModel(r.provider.languageModel(r.modelId), List.of(middleware));
  }

  ImageModel imageModel([String? id]) {
    final r = _resolve(id, ModelType.image);
    return r.provider.imageModel(r.modelId);
  }

  SpeechModel speechModel([String? id]) {
    final r = _resolve(id, ModelType.speech);
    return r.provider.speechModel(r.modelId);
  }

  TranscriptionModel transcriptionModel([String? id]) {
    final r = _resolve(id, ModelType.transcription);
    return r.provider.transcriptionModel(r.modelId);
  }

  VideoModel videoModel([String? id]) {
    final r = _resolve(id, ModelType.video);
    return r.provider.videoModel(r.modelId);
  }

  EmbeddingModel embeddingModel([String? id]) {
    final r = _resolve(id, ModelType.embedding);
    return r.provider.embeddingModel(r.modelId);
  }

  /// A rerank model: `cohere:rerank-v3.5`, `voyage:rerank-2.5`,
  /// `together:Salesforce/Llama-Rank-V1`. With no id, the first set-up
  /// provider of Cohere and Voyage.
  RerankModel rerankModel([String? id]) {
    if (id == null) {
      if (cohere.isConfigured) return cohere.rerankModel(CohereProvider.defaultRerankModel);
      if (voyage.isConfigured) return voyage.rerankModel(VoyageProvider.defaultRerankModel);
      throw UnknownModelException('No rerank model given and neither Cohere nor Voyage is set up.');
    }
    final r = parseModelRef(id, providers: _providers.keys.toSet(), defaultProvider: defaultProvider);
    return provider(r.provider).rerankModel(r.modelId);
  }

  /// A speech-to-speech model: `openai:gpt-realtime`,
  /// `google:gemini-live-2.5-flash-preview`.
  RealtimeModel realtimeModel(String id) {
    final r = parseModelRef(id, providers: _providers.keys.toSet(), defaultProvider: defaultProvider);
    return provider(r.provider).realtimeModel(r.modelId);
  }

  /// A live voice conversation: the microphone streams to [model] and its
  /// spoken answers play as they arrive. Tools in [config] run on their own.
  ///
  /// ```dart
  /// final voice = ai.realtimeVoice('openai:gpt-realtime',
  ///     config: const RealtimeConfig(instructions: 'You are a friendly barista.'));
  /// await voice.start();
  /// ```
  ///
  /// Realtime sessions open a WebSocket straight to the provider, so they
  /// need a real key; they don't go through [proxy].
  RealtimeVoice realtimeVoice(String model, {RealtimeConfig config = const RealtimeConfig()}) =>
      RealtimeVoice(() => realtime(model: model, config: config));

  /// A connected realtime session, for your own audio handling: send
  /// microphone PCM with `sendAudio`, read `events`. [realtimeVoice] does
  /// the microphone and playback for you.
  Future<RealtimeSession> realtime({required String model, RealtimeConfig config = const RealtimeConfig()}) async {
    await ready;
    return realtimeModel(model).connect(config);
  }

  /// Models from one provider, or every configured provider. Use
  /// [catalog] instead for cached, models.dev-enriched lists.
  Future<List<ModelInfo>> listModels({String? provider, ModelType? type, CancelToken? cancelToken}) async {
    final ps = provider == null ? configuredProviders : [this.provider(provider)];
    final lists = await Future.wait([
      for (final p in ps) p.listModels(cancelToken: cancelToken).catchError((Object _) => <ModelInfo>[]),
    ]);
    final all = [for (final l in lists) ...l];
    return type == null ? all : all.where((m) => m.supports(type)).toList();
  }

  /// [documents] ordered by how well they answer [query], best first;
  /// [topN] keeps only the best few. See [rerankModel] for model ids.
  ///
  /// ```dart
  /// final r = await ai.rerank('How do I reset my password?', faqs, topN: 3);
  /// print(r.documents.first);
  /// ```
  Future<RerankResult> rerank(String query, List<String> documents, {String? model, int? topN, CancelToken? cancelToken}) async {
    await ready;
    return rerankModel(model).rerank(query, documents, topN: topN, cancelToken: cancelToken);
  }

  /// Voices for a speech model id (`elevenlabs:eleven_v3`), a provider id
  /// (`google`), or `device` for this device's own voices.
  Future<List<Voice>> listVoices(String modelOrProvider, {String? language}) async {
    if (modelOrProvider == 'device') return DeviceSpeech.instance.voices(language: language);
    if (_providers.containsKey(modelOrProvider)) return provider(modelOrProvider).listVoices(language: language);
    final r = _resolve(modelOrProvider, ModelType.speech);
    return r.provider.listVoices(modelId: r.modelId, language: language);
  }

  // ---------------------------------------------------------------- text

  /// Streams a reply. See [gen.streamText] for every option.
  gen.StreamTextResult streamText({
    String? model,
    String? system,
    String? prompt,
    List<FilePart> files = const [],
    List<Message>? messages,
    List<Tool> tools = const [],
    List<Toolkit> toolkits = const [],
    ToolChoice? toolChoice,
    int? maxSteps,
    bool Function(gen.StepResult step)? stopWhen,
    double? temperature,
    double? topP,
    int? maxOutputTokens,
    List<String>? stopSequences,
    int? seed,
    ReasoningEffort? reasoning,
    bool outputImages = false,
    Map<String, dynamic> providerOptions = const {},
    gen.ToolApproval? onToolApproval,
    void Function(gen.StepResult step)? onStepFinish,
    void Function(gen.GenerateTextResult result)? onFinish,
    CancelToken? cancelToken,
  }) =>
      gen.streamText(
        model: languageModel(model),
        system: system,
        prompt: prompt,
        files: files,
        messages: messages,
        tools: tools,
        toolkits: toolkits,
        toolChoice: toolChoice,
        maxSteps: maxSteps ?? (tools.isEmpty && toolkits.isEmpty ? 1 : 12),
        stopWhen: stopWhen,
        temperature: temperature,
        topP: topP,
        maxOutputTokens: maxOutputTokens,
        stopSequences: stopSequences,
        seed: seed,
        reasoning: reasoning,
        outputImages: outputImages,
        providerOptions: providerOptions,
        onToolApproval: onToolApproval,
        onStepFinish: onStepFinish,
        onFinish: onFinish,
        cancelToken: cancelToken,
      );

  /// Generates a whole reply. With [tools], runs them and lets the model
  /// answer with the results (up to [maxSteps] calls, default 8).
  Future<gen.GenerateTextResult> generateText({
    String? model,
    String? system,
    String? prompt,
    List<FilePart> files = const [],
    List<Message>? messages,
    List<Tool> tools = const [],
    List<Toolkit> toolkits = const [],
    ToolChoice? toolChoice,
    int? maxSteps,
    double? temperature,
    int? maxOutputTokens,
    ReasoningEffort? reasoning,
    bool outputImages = false,
    Map<String, dynamic> providerOptions = const {},
    gen.ToolApproval? onToolApproval,
    void Function(gen.StepResult step)? onStepFinish,
    CancelToken? cancelToken,
  }) =>
      streamText(
        model: model,
        system: system,
        prompt: prompt,
        files: files,
        messages: messages,
        tools: tools,
        toolkits: toolkits,
        toolChoice: toolChoice,
        maxSteps: maxSteps,
        temperature: temperature,
        maxOutputTokens: maxOutputTokens,
        reasoning: reasoning,
        outputImages: outputImages,
        providerOptions: providerOptions,
        onToolApproval: onToolApproval,
        onStepFinish: onStepFinish,
        cancelToken: cancelToken,
      ).result;

  /// Just the answer, as text.
  Future<String> ask(String prompt,
          {String? model, String? system, List<FilePart> files = const [], List<Toolkit> toolkits = const []}) async =>
      (await generateText(model: model, system: system, prompt: prompt, files: files, toolkits: toolkits)).text;

  /// JSON matching [schema], optionally mapped with [fromJson].
  Future<obj.GenerateObjectResult<T>> generateObject<T>({
    required Schema schema,
    String? model,
    T Function(Map<String, dynamic> json)? fromJson,
    String? system,
    String? prompt,
    List<FilePart> files = const [],
    List<Message>? messages,
    double? temperature,
    CancelToken? cancelToken,
  }) =>
      obj.generateObject<T>(
        model: languageModel(model),
        schema: schema,
        fromJson: fromJson,
        system: system,
        prompt: prompt,
        files: files,
        messages: messages,
        temperature: temperature,
        cancelToken: cancelToken,
      );

  /// The JSON object as it is written, growing with each event.
  Stream<Map<String, dynamic>> streamObject({
    required Schema schema,
    String? model,
    String? system,
    String? prompt,
    List<Message>? messages,
    CancelToken? cancelToken,
  }) =>
      obj.streamObject(
          model: languageModel(model), schema: schema, system: system, prompt: prompt, messages: messages, cancelToken: cancelToken);

  /// Picks one of [options] for [prompt].
  Future<String> classify(String prompt, List<String> options, {String? model}) =>
      obj.generateEnum(model: languageModel(model), options: options, prompt: prompt);

  // --------------------------------------------------------------- media

  Future<ImageResult> generateImage({
    required String prompt,
    String? model,
    int n = 1,
    String? size,
    String? aspectRatio,
    int? seed,
    List<Uint8List> referenceImages = const [],
    Uint8List? mask,
    Map<String, dynamic> providerOptions = const {},
    CancelToken? cancelToken,
  }) =>
      media.generateImage(
        model: imageModel(model),
        prompt: prompt,
        n: n,
        size: size,
        aspectRatio: aspectRatio,
        seed: seed,
        referenceImages: referenceImages,
        mask: mask,
        providerOptions: providerOptions,
        cancelToken: cancelToken,
      );

  /// Edits [image] as [prompt] says. With [mask] (a PNG the size of
  /// [image]), only its transparent pixels are repainted (inpainting).
  /// OpenAI's `gpt-image-*` and `dall-e-2`, fal and Replicate models take a
  /// mask.
  ///
  /// ```dart
  /// final out = await ai.editImage(image: photo, mask: sky, prompt: 'A sunset sky', model: 'openai:gpt-image-1');
  /// ```
  Future<ImageResult> editImage({
    required Uint8List image,
    required String prompt,
    Uint8List? mask,
    List<Uint8List> moreImages = const [],
    String? model,
    int n = 1,
    String? size,
    Map<String, dynamic> providerOptions = const {},
    CancelToken? cancelToken,
  }) =>
      generateImage(
        prompt: prompt,
        model: model,
        n: n,
        size: size,
        referenceImages: [image, ...moreImages],
        mask: mask,
        providerOptions: providerOptions,
        cancelToken: cancelToken,
      );

  /// Audio of [text]. See [speak] to also play it.
  Future<GeneratedFile> generateSpeech({
    required String text,
    String? model,
    String? voice,
    double? speed,
    String? instructions,
    String? language,
    Map<String, dynamic> providerOptions = const {},
    CancelToken? cancelToken,
  }) =>
      media.generateSpeech(
        model: speechModel(model),
        text: text,
        voice: voice,
        speed: speed,
        instructions: instructions,
        language: language,
        providerOptions: providerOptions,
        cancelToken: cancelToken,
      );

  /// Reads [text] aloud. `model: 'device'` (or no speech model set up)
  /// uses the device voice; otherwise a cloud voice, falling back to the
  /// device voice if it fails.
  Future<void> speak(String text, {String? model, String? voice, double speed = 1, String? language}) async {
    final words = DeviceSpeech.clean(text);
    if (words.isEmpty) return;
    final useDevice = model == 'device' || (model == null && !_hasSpeechDefault);
    if (!useDevice) {
      try {
        for (final part in DeviceSpeech.chunk(words, size: 2000)) {
          final audio = await generateSpeech(text: part, model: model, voice: voice, speed: speed, language: language);
          await AiAudio.instance.play(audio, wait: true);
        }
        return;
      } catch (e) {
        debugPrint('[omni_ai] cloud voice failed, using the device voice: $e');
      }
    }
    await DeviceSpeech.instance.speak(words, voice: model == 'device' ? voice : null, rate: speed, language: language);
  }

  bool get _hasSpeechDefault =>
      defaultModels.containsKey(ModelType.speech) || configuredProviders.any((p) => p.defaultModels.containsKey(ModelType.speech));

  /// Stops [speak].
  Future<void> stopSpeaking() async {
    await AiAudio.instance.stop();
    await DeviceSpeech.instance.stop();
  }

  Future<TranscriptionResult> transcribe({
    required Uint8List audio,
    String? model,
    String? mediaType,
    String? language,
    String? prompt,
    CancelToken? cancelToken,
  }) =>
      media.transcribe(
          model: transcriptionModel(model),
          audio: audio,
          mediaType: mediaType,
          language: language,
          prompt: prompt,
          cancelToken: cancelToken);

  /// A microphone helper: `model: null` uses the device recognizer (live,
  /// free); a model id records and transcribes in the cloud.
  Dictation dictation({String? model, String? language}) =>
      Dictation(model: model == null || model == 'device' ? null : transcriptionModel(model), language: language);

  Future<GeneratedFile> generateVideo({
    required String prompt,
    String? model,
    int? duration,
    String? aspectRatio,
    String? resolution,
    bool? audio,
    Uint8List? image,
    void Function(String status)? onStatus,
    Duration timeout = const Duration(minutes: 10),
    Map<String, dynamic> providerOptions = const {},
    CancelToken? cancelToken,
  }) =>
      media.generateVideo(
        model: videoModel(model),
        prompt: prompt,
        duration: duration,
        aspectRatio: aspectRatio,
        resolution: resolution,
        audio: audio,
        image: image,
        onStatus: onStatus,
        timeout: timeout,
        providerOptions: providerOptions,
        cancelToken: cancelToken,
      );

  Future<List<double>> embed(String value, {String? model, int? dimensions}) =>
      media.embed(model: embeddingModel(model), value: value, dimensions: dimensions);

  Future<EmbeddingResult> embedMany(List<String> values, {String? model, int? dimensions}) =>
      media.embedMany(model: embeddingModel(model), values: values, dimensions: dimensions);

  /// A sound effect from ElevenLabs.
  Future<GeneratedFile> generateSoundEffect(String prompt, {double? durationSeconds}) =>
      elevenLabs.soundEffect(prompt, durationSeconds: durationSeconds);

  /// Music from ElevenLabs.
  Future<GeneratedFile> generateMusic(String prompt, {Duration length = const Duration(seconds: 30)}) =>
      elevenLabs.music(prompt, length: length);

  /// Estimated USD for [usage] on [modelId], from the catalog's prices.
  double? estimateCost(String modelId, Usage usage) =>
      usage.cost ??
      catalog
          .byId(modelId.contains(':') ? modelId : '$defaultProvider:$modelId')
          ?.estimateCost(usage.inputTokens, usage.outputTokens, cachedInput: usage.cachedInputTokens);
}
