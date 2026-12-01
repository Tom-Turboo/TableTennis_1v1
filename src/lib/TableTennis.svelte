<script lang="ts">
  import { onMount } from 'svelte'
  import type { RealtimeChannel } from '@supabase/supabase-js'
  import {
    broadcastRoomEvent,
    createRoom,
    ensureUserId,
    generateRoomCode,
    joinRoom,
    leaveRoom,
    removeRoomChannel,
    startRoom,
    subscribeToRoom,
    type GameRoom,
    type RoomPresence,
    type RoomRole,
  } from './multiplayer'
  import { requireSupabase, supabase, type MatchResult } from './supabase'

  // ── Constants ──────────────────────────────────────
  const CANVAS_W = 900
  const CANVAS_H = 600
  const TABLE_MARGIN = 40
  const PADDLE_W = 18
  const PADDLE_H = 100
  const BALL_RADIUS = 11
  const MAX_BALL_SPEED = 17
  const INITIAL_BALL_SPEED = 6.5
  const WINNING_SCORE = 11
  const TRAIL_LENGTH = 16
  const SERVE_DELAY_FRAMES = 90

  const TX = TABLE_MARGIN
  const TY = TABLE_MARGIN
  const TW = CANVAS_W - 2 * TABLE_MARGIN
  const TH = CANVAS_H - 2 * TABLE_MARGIN
  const NET_X = CANVAS_W / 2

  const LEFT_COLOR = '#3bb4f7'
  const RIGHT_COLOR = '#ff7849'

  // ── Types ──────────────────────────────────────────
  type GadgetType = 'speed' | 'giant' | 'curve'

  interface Gadget {
    type: GadgetType
    x: number
    y: number
    radius: number
    spawnTime: number
    life: number
    maxLife: number
    bob: number
  }

  interface Ball {
    x: number
    y: number
    vx: number
    vy: number
    radius: number
    trail: { x: number; y: number }[]
  }

  interface Paddle {
    x: number
    y: number
    vx: number
    vy: number
    w: number
    h: number
    team: number
    minX: number
    maxX: number
    minY: number
    maxY: number
    up: string
    down: string
    left: string
    right: string
    squash: number
  }

  interface Particle {
    x: number
    y: number
    vx: number
    vy: number
    life: number
    maxLife: number
    color: string
    size: number
  }

  interface OnlineInput {
    player_id: string
    x: number
    y: number
    mouse_y?: number
  }

  interface GameSnapshot {
    gameState: 'playing' | 'gameover'
    scores: [number, number]
    rallyCount: number
    maxRally: number
    winner: number
    servingDirection: number
    serveDelay: number
    ball: Pick<Ball, 'x' | 'y' | 'vx' | 'vy' | 'radius' | 'trail'>
    paddles: Array<Pick<Paddle, 'x' | 'y' | 'vx' | 'vy' | 'w' | 'h' | 'squash'>>
    gadgets: Array<Pick<Gadget, 'type' | 'x' | 'y' | 'radius' | 'life' | 'maxLife' | 'bob'>>
  }

  // ── Reactive state (template-facing) ───────────────
  let gameState = $state<'menu' | 'playing' | 'gameover' | 'leaderboard'>('menu')
  let scores = $state<[number, number]>([0, 0])
  let rallyCount = $state(0)
  let maxRally = $state(0)
  let winner = $state(-1)
  let leftMouseMode = $state(false)
  let rightMouseMode = $state(false)
  let savedProgress = $state<SavedState | null>(null)
  let playerName = $state('')
  let matchSaved = $state(false)
  let savingMatch = $state(false)
  let saveError = $state('')
  let leaderboard = $state<MatchResult[]>([])
  let loadingLeaderboard = $state(false)
  let leaderboardError = $state('')
  let gameMode = $state<'2p' | 'bot' | 'online'>('2p')
  let botDifficulty = $state<'easy' | 'medium' | 'hard'>('medium')
  let multiplayerRoom = $state<GameRoom | null>(null)
  let multiplayerRole = $state<RoomRole | null>(null)
  let multiplayerUserId = ''
  let roomCodeToJoin = $state('')
  let multiplayerBusy = $state(false)
  let multiplayerError = $state('')
  let multiplayerMessage = $state('')
  let opponentConnected = $state(false)
  let hostDisplayName = $state('')
  let guestDisplayName = $state('')
  let multiplayerChannel: RealtimeChannel | null = null
  let remoteInput: Omit<OnlineInput, 'player_id'> & { receivedAt: number } = {
    x: 0,
    y: 0,
    receivedAt: 0,
  }
  let lastInputSentAt = 0
  let lastSnapshotSentAt = 0
  let lastNetworkErrorAt = 0

  // ── Local storage persistence ──────────────────────
  const STORAGE_KEY = 'table-tennis-1v1'

  interface SavedState {
    gameState: 'menu' | 'playing' | 'gameover'
    scores: [number, number]
    rallyCount: number
    winner: number
    leftMouseMode: boolean
    rightMouseMode: boolean
    servingDirection: number
    maxRally: number
    gameMode: '2p' | 'bot'
    botDifficulty: 'easy' | 'medium' | 'hard'
  }

  function saveState() {
    const data: SavedState = {
      gameState: gameState === 'leaderboard' ? 'menu' : gameState,
      scores: [...scores] as [number, number],
      rallyCount,
      winner,
      leftMouseMode,
      rightMouseMode,
      servingDirection,
      maxRally,
      gameMode: gameMode === 'bot' ? 'bot' : '2p',
      botDifficulty,
    }
    try {
      localStorage.setItem(STORAGE_KEY, JSON.stringify(data))
    } catch {
      // localStorage may be unavailable (private mode, quota)
    }
  }

  function loadState(): SavedState | null {
    try {
      const raw = localStorage.getItem(STORAGE_KEY)
      if (!raw) return null
      const data = JSON.parse(raw) as SavedState
      if (!data || !Array.isArray(data.scores) || data.scores.length !== 2) return null
      return data
    } catch {
      return null
    }
  }

  function clearSavedState() {
    try {
      localStorage.removeItem(STORAGE_KEY)
    } catch {
      // ignore
    }
  }

  // Auto-save whenever reactive state changes (after initial settings restore)
  let initialized = false
  $effect(() => {
    gameState
    scores
    rallyCount
    winner
    leftMouseMode
    rightMouseMode
    servingDirection
    gameMode
    botDifficulty
    if (initialized && gameMode !== 'online') saveState()
  })

  // ── Supabase stats ─────────────────────────────────
  function getErrorMessage(error: unknown): string {
    return error instanceof Error ? error.message : String(error)
  }

  async function saveMatchResult() {
    if (matchSaved || savingMatch) return
    if (gameMode === 'online' && multiplayerRole !== 'host') return
    const name = playerName.trim() || 'Anonymous'
    savingMatch = true
    saveError = ''
    try {
      const { error } = await requireSupabase().from('match_results').insert({
        player_name: name.slice(0, 24),
        winner,
        left_score: scores[0],
        right_score: scores[1],
        longest_rally: maxRally,
      })
      if (error) throw error
      matchSaved = true
      await loadLeaderboard()
    } catch (error) {
      saveError = `Could not save score: ${getErrorMessage(error)}`
    } finally {
      savingMatch = false
    }
  }

  async function loadLeaderboard() {
    loadingLeaderboard = true
    leaderboardError = ''
    try {
      const { data, error } = await requireSupabase()
        .from('match_results')
        .select('player_name, winner, left_score, right_score, longest_rally, created_at')
        .order('created_at', { ascending: false })
        .limit(10)
      if (error) throw error
      leaderboard = data as MatchResult[]
    } catch (error) {
      leaderboardError = getErrorMessage(error)
    } finally {
      loadingLeaderboard = false
    }
  }

  // ── Non-reactive game objects ──────────────────────
  let canvas: HTMLCanvasElement
  let ctx: CanvasRenderingContext2D
  let ball: Ball
  let paddles: Paddle[]
  let particles: Particle[] = []
  let keys = new Set<string>()
  let animationId = 0
  let serveDelay = 0
  let servingDirection = 1
  let audioCtx: AudioContext | null = null
  let shakeX = 0
  let shakeY = 0
  let shakeIntensity = 0
  let mouseY = 0
  let mouseInside = false
  let gadgets: Gadget[] = []
  let exchangesSinceGadget = 0
  const GADGET_INTERVAL = 3
  const GADGET_RADIUS = 16
  const GADGET_LIFE = 480
  let giantPaddleTimers = [0, 0]
  const GIANT_PADDLE_DURATION = 300
  const GIANT_PADDLE_H = 180
  let curveTimer = 0
  const CURVE_DURATION = 240

  function isRecord(value: unknown): value is Record<string, unknown> {
    return typeof value === 'object' && value !== null
  }

  function isFiniteNumber(value: unknown): value is number {
    return typeof value === 'number' && Number.isFinite(value)
  }

  function hasFiniteNumbers(value: unknown, keys: string[]): value is Record<string, number> {
    return isRecord(value) && keys.every((key) => isFiniteNumber(value[key]))
  }

  function isGameSnapshot(value: unknown): value is GameSnapshot {
    if (!isRecord(value) || (value.gameState !== 'playing' && value.gameState !== 'gameover')) return false
    if (!Array.isArray(value.scores) || value.scores.length !== 2 || !value.scores.every(isFiniteNumber)) return false
    if (!Array.isArray(value.paddles) || value.paddles.length !== 2) return false
    if (!value.paddles.every((paddle) => hasFiniteNumbers(paddle, ['x', 'y', 'vx', 'vy', 'w', 'h', 'squash']))) return false
    if (!Array.isArray(value.gadgets) || value.gadgets.length > 2) return false
    if (!value.gadgets.every((gadget) =>
      isRecord(gadget)
      && (gadget.type === 'speed' || gadget.type === 'giant' || gadget.type === 'curve')
      && hasFiniteNumbers(gadget, ['x', 'y', 'radius', 'life', 'maxLife', 'bob'])
    )) return false
    if (
      !hasFiniteNumbers(value.ball, ['x', 'y', 'vx', 'vy', 'radius'])
      || !Array.isArray(value.ball.trail)
      || !value.ball.trail.every((point) => hasFiniteNumbers(point, ['x', 'y']))
      || !isFiniteNumber(value.rallyCount)
      || !isFiniteNumber(value.maxRally)
      || !isFiniteNumber(value.winner)
      || !isFiniteNumber(value.servingDirection)
      || !isFiniteNumber(value.serveDelay)
    ) return false
    return true
  }

  function getGameSnapshot(): GameSnapshot {
    return {
      gameState: gameState === 'gameover' ? 'gameover' : 'playing',
      scores: [scores[0], scores[1]],
      rallyCount,
      maxRally,
      winner,
      servingDirection,
      serveDelay,
      ball: {
        x: ball.x,
        y: ball.y,
        vx: ball.vx,
        vy: ball.vy,
        radius: ball.radius,
        trail: ball.trail.map((point) => ({ x: point.x, y: point.y })),
      },
      paddles: paddles.map(({ x, y, vx, vy, w, h, squash }) => ({ x, y, vx, vy, w, h, squash })),
      gadgets: gadgets.map(({ type, x, y, radius, life, maxLife, bob }) => ({
        type,
        x,
        y,
        radius,
        life,
        maxLife,
        bob,
      })),
    }
  }

  function applyGameSnapshot(snapshot: GameSnapshot) {
    scores = [snapshot.scores[0], snapshot.scores[1]]
    rallyCount = snapshot.rallyCount
    maxRally = snapshot.maxRally
    winner = snapshot.winner
    servingDirection = snapshot.servingDirection
    serveDelay = snapshot.serveDelay

    ball.x = snapshot.ball.x
    ball.y = snapshot.ball.y
    ball.vx = snapshot.ball.vx
    ball.vy = snapshot.ball.vy
    ball.radius = snapshot.ball.radius
    ball.trail = snapshot.ball.trail.map((point) => ({ x: point.x, y: point.y }))

    for (let i = 0; i < paddles.length; i++) {
      Object.assign(paddles[i], snapshot.paddles[i])
    }
    gadgets = snapshot.gadgets.map((gadget) => ({ ...gadget, spawnTime: Date.now() }))
    gameState = snapshot.gameState
  }

  function reportNetworkError(error: unknown) {
    const now = Date.now()
    if (now - lastNetworkErrorAt < 2000) return
    lastNetworkErrorAt = now
    multiplayerError = `Multiplayer connection error: ${getErrorMessage(error)}`
  }

  function handleRoomInput(payload: unknown) {
    if (
      multiplayerRole !== 'host'
      || !isRecord(payload)
      || payload.player_id !== multiplayerRoom?.guest_id
      || !isFiniteNumber(payload.x)
      || !isFiniteNumber(payload.y)
      || Math.abs(payload.x) > 1
      || Math.abs(payload.y) > 1
      || (payload.mouse_y !== undefined && !isFiniteNumber(payload.mouse_y))
    ) return

    remoteInput = {
      x: payload.x,
      y: payload.y,
      receivedAt: Date.now(),
      ...(isFiniteNumber(payload.mouse_y) ? { mouse_y: payload.mouse_y } : {}),
    }
  }

  function handleRoomStart(payload: unknown) {
    if (
      multiplayerRole !== 'guest'
      || !isRecord(payload)
      || payload.player_id !== multiplayerRoom?.host_id
      || !isGameSnapshot(payload.snapshot)
    ) return

    applyGameSnapshot(payload.snapshot)
    multiplayerMessage = 'Match started'
  }

  function handleRoomState(payload: unknown) {
    if (
      multiplayerRole !== 'guest'
      || !isRecord(payload)
      || payload.player_id !== multiplayerRoom?.host_id
      || !isGameSnapshot(payload.snapshot)
    ) return

    applyGameSnapshot(payload.snapshot)
  }

  function handlePresenceChange(users: RoomPresence[]) {
    if (!multiplayerUserId || !multiplayerRoom || !multiplayerRole) return
    const self = users.find((user) => user.user_id === multiplayerUserId)
    const otherUser = users.find((user) => user.user_id !== multiplayerUserId)

    if (multiplayerRole === 'host') {
      if (self) hostDisplayName = self.display_name
      if (otherUser) {
        multiplayerRoom = { ...multiplayerRoom, guest_id: otherUser.user_id }
        guestDisplayName = otherUser.display_name
      }
    } else {
      if (self) guestDisplayName = self.display_name
      const host = users.find((user) => user.user_id === multiplayerRoom?.host_id)
      if (host) hostDisplayName = host.display_name
    }

    const expectedOpponentId = multiplayerRole === 'host'
      ? multiplayerRoom.guest_id
      : multiplayerRoom.host_id
    opponentConnected = !!expectedOpponentId && users.some((user) => user.user_id === expectedOpponentId)

    if (!opponentConnected && multiplayerRole === 'host') {
      remoteInput = { x: 0, y: 0, receivedAt: 0 }
    }
    multiplayerMessage = opponentConnected ? 'Opponent connected' : 'Waiting for opponent to connect'
  }

  function connectToRoom(room: GameRoom, userId: string, role: RoomRole) {
    const displayName = playerName.trim().slice(0, 24) || (role === 'host' ? 'Host' : 'Guest')
    if (!playerName.trim()) playerName = displayName
    multiplayerRoom = room
    multiplayerUserId = userId
    multiplayerRole = role
    hostDisplayName = role === 'host' ? displayName : 'Host'
    guestDisplayName = role === 'guest' ? displayName : ''
    gameMode = 'online'
    opponentConnected = false
    multiplayerError = ''
    multiplayerMessage = 'Connecting to room...'
    remoteInput = { x: 0, y: 0, receivedAt: 0 }

    multiplayerChannel = subscribeToRoom(room, userId, displayName, {
      onInput: handleRoomInput,
      onStart: handleRoomStart,
      onState: handleRoomState,
      onPresenceChange: handlePresenceChange,
      onStatus: (status, error) => {
        if (status === 'SUBSCRIBED') {
          multiplayerError = ''
          multiplayerMessage = 'Connected to room'
        } else if (status === 'CHANNEL_ERROR' || status === 'TIMED_OUT' || status === 'PRESENCE_ERROR') {
          opponentConnected = false
          reportNetworkError(error ?? new Error(status))
        }
      },
    })
  }

  function isRoomCodeCollision(error: unknown): boolean {
    return isRecord(error) && error.code === '23505'
  }

  async function createOnlineRoom() {
    if (multiplayerBusy) return
    multiplayerBusy = true
    multiplayerError = ''
    try {
      const userId = await ensureUserId()
      let room: GameRoom | null = null
      let lastError: unknown = null

      for (let attempt = 0; attempt < 5; attempt++) {
        try {
          room = await createRoom(generateRoomCode())
          break
        } catch (error) {
          if (!isRoomCodeCollision(error)) throw error
          lastError = error
        }
      }

      if (!room) throw lastError ?? new Error('Could not generate an available room code.')
      connectToRoom(room, userId, 'host')
    } catch (error) {
      multiplayerError = getErrorMessage(error)
    } finally {
      multiplayerBusy = false
    }
  }

  async function joinOnlineRoom() {
    if (multiplayerBusy) return
    multiplayerBusy = true
    multiplayerError = ''
    try {
      const code = roomCodeToJoin.trim().toUpperCase()
      if (!/^[A-HJ-NP-Z2-9]{8}$/.test(code)) {
        throw new Error('Enter the 8-character room code.')
      }

      const userId = await ensureUserId()
      const room = await joinRoom(code)
      if (room.host_id === userId) {
        throw new Error('You created this room. Join it from another browser or device.')
      }
      connectToRoom(room, userId, 'guest')
      roomCodeToJoin = code
    } catch (error) {
      multiplayerError = getErrorMessage(error)
    } finally {
      multiplayerBusy = false
    }
  }

  async function leaveOnlineRoom() {
    if (multiplayerBusy) return
    multiplayerBusy = true
    const room = multiplayerRoom
    const channel = multiplayerChannel
    const errors: string[] = []

    if (channel) {
      try {
        await removeRoomChannel(channel)
      } catch (error) {
        errors.push(getErrorMessage(error))
      }
    }
    if (room) {
      try {
        await leaveRoom(room.id)
      } catch (error) {
        errors.push(getErrorMessage(error))
      }
    }

    multiplayerChannel = null
    multiplayerRoom = null
    multiplayerRole = null
    multiplayerUserId = ''
    opponentConnected = false
    multiplayerMessage = ''
    multiplayerError = errors.length ? errors.join('; ') : ''
    gameMode = '2p'
    gameState = 'menu'
    multiplayerBusy = false
  }

  function createOnlineInput(): OnlineInput {
    const x = Number(keys.has('arrowright')) - Number(keys.has('arrowleft'))
    const y = Number(keys.has('arrowdown')) - Number(keys.has('arrowup'))
    const input: OnlineInput = { player_id: multiplayerUserId, x, y }
    if (rightMouseMode && mouseInside) input.mouse_y = mouseY
    return input
  }

  function sendOnlineInput(force = false) {
    if (gameState !== 'playing' || multiplayerRole !== 'guest' || !multiplayerChannel) return
    const now = Date.now()
    if (!force && now - lastInputSentAt < 50) return
    lastInputSentAt = now
    void broadcastRoomEvent(multiplayerChannel, 'input', createOnlineInput()).catch(reportNetworkError)
  }

  function sendOnlineSnapshot(event: 'start' | 'state') {
    if (multiplayerRole !== 'host' || !multiplayerChannel) return
    void broadcastRoomEvent(multiplayerChannel, event, {
      player_id: multiplayerUserId,
      snapshot: getGameSnapshot(),
    }).catch(reportNetworkError)
  }

  async function startOnlineGame() {
    if (!multiplayerRoom || multiplayerRole !== 'host' || !opponentConnected) {
      multiplayerError = 'Wait for your opponent to connect before starting.'
      return
    }

    multiplayerBusy = true
    multiplayerError = ''
    try {
      await startRoom(multiplayerRoom.id)
      initializeGame()
      sendOnlineSnapshot('start')
      multiplayerMessage = 'Match started'
    } catch (error) {
      multiplayerError = getErrorMessage(error)
    } finally {
      multiplayerBusy = false
    }
  }

  // ── Audio ──────────────────────────────────────────
  function initAudio() {
    if (!audioCtx) {
      audioCtx = new (window.AudioContext || (window as any).webkitAudioContext)()
    }
  }

  function playSound(freq: number, duration: number, type: OscillatorType = 'square', volume = 0.1) {
    if (!audioCtx) return
    const osc = audioCtx.createOscillator()
    const gain = audioCtx.createGain()
    osc.type = type
    osc.frequency.value = freq
    gain.gain.setValueAtTime(volume, audioCtx.currentTime)
    gain.gain.exponentialRampToValueAtTime(0.001, audioCtx.currentTime + duration)
    osc.connect(gain)
    gain.connect(audioCtx.destination)
    osc.start()
    osc.stop(audioCtx.currentTime + duration)
  }

  // ── Initialization ─────────────────────────────────
  function createPaddles(): Paddle[] {
    const leftMaxX = NET_X - PADDLE_W - 4
    const rightMinX = NET_X + 4
    const py = TY + TH / 2 - PADDLE_H / 2

    return [
      {
        x: TX + 60, y: py, vx: 0, vy: 0, w: PADDLE_W, h: PADDLE_H,
        team: 0,
        minX: TX + 5, maxX: leftMaxX, minY: TY + 5, maxY: TY + TH - PADDLE_H - 5,
        up: 'w', down: 's', left: 'a', right: 'd',
        squash: 1,
      },
      {
        x: TX + TW - 60 - PADDLE_W, y: py, vx: 0, vy: 0, w: PADDLE_W, h: PADDLE_H,
        team: 1,
        minX: rightMinX, maxX: TX + TW - PADDLE_W - 5, minY: TY + 5, maxY: TY + TH - PADDLE_H - 5,
        up: 'arrowup', down: 'arrowdown', left: 'arrowleft', right: 'arrowright',
        squash: 1,
      },
    ]
  }

  function createBall(): Ball {
    return { x: CANVAS_W / 2, y: CANVAS_H / 2, vx: 0, vy: 0, radius: BALL_RADIUS, trail: [] }
  }

  function serveBall(direction: number) {
    ball.x = CANVAS_W / 2
    ball.y = CANVAS_H / 2 + (Math.random() - 0.5) * 100
    const angle = (Math.random() - 0.5) * 0.5
    ball.vx = direction * INITIAL_BALL_SPEED * Math.cos(angle)
    ball.vy = INITIAL_BALL_SPEED * Math.sin(angle)
    ball.trail = []
  }

  // ── Gadgets ───────────────────────────────────────
  function maybeSpawnGadget() {
    exchangesSinceGadget++
    if (exchangesSinceGadget < GADGET_INTERVAL) return
    if (gadgets.length >= 2) return
    exchangesSinceGadget = 0

    const types: GadgetType[] = ['speed', 'giant', 'curve']
    const type = types[Math.floor(Math.random() * types.length)]
    const x = TX + 120 + Math.random() * (TW - 240)
    const y = TY + 60 + Math.random() * (TH - 120)
    gadgets.push({
      type, x, y, radius: GADGET_RADIUS,
      spawnTime: Date.now(), life: GADGET_LIFE, maxLife: GADGET_LIFE, bob: 0,
    })
    playSound(600, 0.1, 'triangle', 0.06)
  }

  function checkGadgetCollision(gadget: Gadget): boolean {
    const dx = ball.x - gadget.x
    const dy = ball.y - gadget.y
    const dist = Math.hypot(dx, dy)
    if (dist < ball.radius + gadget.radius) {
      applyGadget(gadget)
      spawnGadgetPickupParticles(gadget.x, gadget.y, gadgetColor(gadget.type))
      return true
    }
    gadget.bob += 0.08
    gadget.life--
    return gadget.life <= 0
  }

  function gadgetColor(type: GadgetType): string {
    return type === 'speed' ? '#fbbf24' : type === 'giant' ? '#22c55e' : '#e879f9'
  }

  function applyGadget(g: Gadget) {
    if (g.type === 'speed') {
      const speed = Math.hypot(ball.vx, ball.vy)
      const boost = Math.min(speed * 1.5, MAX_BALL_SPEED)
      const angle = Math.atan2(ball.vy, ball.vx)
      ball.vx = Math.cos(angle) * boost
      ball.vy = Math.sin(angle) * boost
      shakeIntensity = 10
      playSound(800, 0.15, 'square', 0.12)
    } else if (g.type === 'giant') {
      const dir = ball.vx > 0 ? 0 : 1
      giantPaddleTimers[dir] = GIANT_PADDLE_DURATION
      const p = paddles[dir]
      const cy = p.y + p.h / 2
      p.h = GIANT_PADDLE_H
      p.maxY = TY + TH - GIANT_PADDLE_H - 5
      p.y = Math.max(p.minY, Math.min(p.maxY, cy - GIANT_PADDLE_H / 2))
      playSound(500, 0.2, 'sine', 0.1)
    } else {
      curveTimer = CURVE_DURATION
      playSound(400, 0.2, 'triangle', 0.1)
    }
  }

  function spawnGadgetPickupParticles(x: number, y: number, color: string) {
    for (let i = 0; i < 20; i++) {
      const angle = Math.random() * Math.PI * 2
      const speed = 2 + Math.random() * 5
      particles.push({ x, y, vx: Math.cos(angle) * speed, vy: Math.sin(angle) * speed, life: 40, maxLife: 40, color, size: 2 + Math.random() * 3 })
    }
  }

  function drawGadgets() {
    for (const g of gadgets) {
      const yOff = Math.sin(g.bob) * 4
      const cx = g.x
      const cy = g.y + yOff
      const color = gadgetColor(g.type)
      const alpha = g.life < 60 ? g.life / 60 : 1

      ctx.globalAlpha = alpha
      ctx.shadowColor = color
      ctx.shadowBlur = 20

      if (g.type === 'speed') {
        drawLightning(cx, cy, g.radius, color)
      } else if (g.type === 'giant') {
        drawStar(cx, cy, g.radius, color)
      } else {
        drawSpiral(cx, cy, g.radius, color)
      }

      ctx.shadowColor = 'transparent'
      ctx.shadowBlur = 0
      ctx.globalAlpha = 1
    }
  }

  function drawLightning(cx: number, cy: number, r: number, color: string) {
    ctx.fillStyle = color
    ctx.beginPath()
    ctx.moveTo(cx + r * 0.2, cy - r)
    ctx.lineTo(cx - r * 0.5, cy + r * 0.1)
    ctx.lineTo(cx, cy + r * 0.1)
    ctx.lineTo(cx - r * 0.2, cy + r)
    ctx.lineTo(cx + r * 0.5, cy - r * 0.1)
    ctx.lineTo(cx, cy - r * 0.1)
    ctx.closePath()
    ctx.fill()
    ctx.strokeStyle = 'rgba(255,255,255,0.4)'
    ctx.lineWidth = 1.5
    ctx.stroke()
  }

  function drawStar(cx: number, cy: number, r: number, color: string) {
    ctx.fillStyle = color
    ctx.beginPath()
    const spikes = 5
    const outer = r
    const inner = r * 0.45
    for (let i = 0; i < spikes * 2; i++) {
      const angle = (i / (spikes * 2)) * Math.PI * 2 - Math.PI / 2
      const rad = i % 2 === 0 ? outer : inner
      const px = cx + Math.cos(angle) * rad
      const py = cy + Math.sin(angle) * rad
      if (i === 0) ctx.moveTo(px, py)
      else ctx.lineTo(px, py)
    }
    ctx.closePath()
    ctx.fill()
  }

  function drawSpiral(cx: number, cy: number, r: number, color: string) {
    ctx.strokeStyle = color
    ctx.lineWidth = 3
    ctx.beginPath()
    for (let t = 0; t < Math.PI * 4; t += 0.15) {
      const rad = (t / (Math.PI * 4)) * r
      const px = cx + Math.cos(t) * rad
      const py = cy + Math.sin(t) * rad
      if (t === 0) ctx.moveTo(px, py)
      else ctx.lineTo(px, py)
    }
    ctx.stroke()
    ctx.fillStyle = color
    ctx.beginPath()
    ctx.arc(cx, cy, 3, 0, Math.PI * 2)
    ctx.fill()
  }

  // ── Game logic ─────────────────────────────────────
  function update() {
    if (serveDelay > 0) {
      serveDelay--
      if (serveDelay === 0) serveBall(servingDirection)
      // Still allow paddle movement during serve delay
      updatePaddles()
      return
    }

    updatePaddles()

    // Curve effect
    if (curveTimer > 0) {
      curveTimer--
      const perp = Math.atan2(ball.vy, ball.vx) + Math.PI / 2
      ball.vx += Math.cos(perp) * 0.08 * Math.sin(curveTimer * 0.1)
      ball.vy += Math.sin(perp) * 0.08 * Math.sin(curveTimer * 0.1)
    }

    // Move ball
    ball.x += ball.vx
    ball.y += ball.vy

    // Trail
    ball.trail.push({ x: ball.x, y: ball.y })
    if (ball.trail.length > TRAIL_LENGTH) ball.trail.shift()

    // Top/bottom wall bounce
    if (ball.y - ball.radius < TY) {
      ball.y = TY + ball.radius
      ball.vy = Math.abs(ball.vy)
      playSound(200, 0.04, 'sine', 0.06)
    }
    if (ball.y + ball.radius > TY + TH) {
      ball.y = TY + TH - ball.radius
      ball.vy = -Math.abs(ball.vy)
      playSound(200, 0.04, 'sine', 0.06)
    }

    // Paddle collision
    for (const p of paddles) {
      if (p.team === 0 && ball.vx >= 0) continue
      if (p.team === 1 && ball.vx <= 0) continue

      if (
        ball.x + ball.radius >= p.x &&
        ball.x - ball.radius <= p.x + p.w &&
        ball.y + ball.radius >= p.y &&
        ball.y - ball.radius <= p.y + p.h
      ) {
        const centerY = p.y + p.h / 2
        const offset = Math.max(-1, Math.min(1, (ball.y - centerY) / (p.h / 2)))
        const speed = Math.min(Math.hypot(ball.vx, ball.vy) * 1.07, MAX_BALL_SPEED)
        const angle = offset * 0.6

        ball.vx = (p.team === 0 ? 1 : -1) * speed * Math.cos(angle)
        ball.vy = speed * Math.sin(angle)

        // Add paddle velocity influence for "english"
        ball.vy += p.vy * 0.25

        if (Math.abs(offset) < 0.08) ball.vy += (Math.random() - 0.5) * 1.5

        // Push ball out of paddle
        ball.x = p.team === 0 ? p.x + p.w + ball.radius + 1 : p.x - ball.radius - 1

        // Squash effect
        p.squash = 0.6

        rallyCount++
        if (rallyCount > maxRally) maxRally = rallyCount
        maybeSpawnGadget()
        spawnHitParticles(ball.x, ball.y, p.team === 0 ? LEFT_COLOR : RIGHT_COLOR)
        shakeIntensity = Math.min(6, rallyCount * 0.15)
        playSound(360 + rallyCount * 10, 0.07, 'square', 0.09)
      }
    }

    // Gadget collision
    gadgets = gadgets.filter((g) => !checkGadgetCollision(g))

    // Scoring
    if (ball.x + ball.radius < TX) {
      scorePoint(1)
    } else if (ball.x - ball.radius > TX + TW) {
      scorePoint(0)
    }

    // Update particles
    for (let i = particles.length - 1; i >= 0; i--) {
      const p = particles[i]
      p.x += p.vx
      p.y += p.vy
      p.vy += 0.12
      p.life--
      if (p.life <= 0) particles.splice(i, 1)
    }

    // Update squash recovery & giant paddle timers
    for (let i = 0; i < paddles.length; i++) {
      paddles[i].squash += (1 - paddles[i].squash) * 0.15
      if (giantPaddleTimers[i] > 0) {
        giantPaddleTimers[i]--
        if (giantPaddleTimers[i] === 0) {
          const targetH = PADDLE_H
          const cy = paddles[i].y + paddles[i].h / 2
          paddles[i].h = targetH
          paddles[i].y = Math.max(paddles[i].minY, Math.min(paddles[i].maxY + (GIANT_PADDLE_H - PADDLE_H), cy - targetH / 2))
          paddles[i].maxY = TY + TH - targetH - 5
        }
      }
    }

    // Screen shake decay
    shakeIntensity *= 0.85
    shakeX = (Math.random() - 0.5) * shakeIntensity
    shakeY = (Math.random() - 0.5) * shakeIntensity
  }

  function updatePaddles() {
    const accel = 1.2
    const friction = 0.82
    const maxSpeed = 9

    for (const p of paddles) {
      const idx = paddles.indexOf(p)
      const remotePaddle = gameMode === 'online' && multiplayerRole === 'host' && idx === 1
      const useMouse = idx === 0 ? leftMouseMode : gameMode !== 'online' && rightMouseMode

      if (remotePaddle && typeof remoteInput.mouse_y === 'number' && Date.now() - remoteInput.receivedAt < 300) {
        const targetY = remoteInput.mouse_y - p.h / 2
        const diff = targetY - p.y
        p.vy = Math.max(-maxSpeed, Math.min(maxSpeed, diff * 0.25))
        p.vx *= friction
      } else if (gameMode === 'bot' && idx === 1) {
        const botSpeed = botDifficulty === 'easy' ? 3.0 : botDifficulty === 'medium' ? 4.5 : 6.5
        const botError = botDifficulty === 'easy' ? 120 : botDifficulty === 'medium' ? 75 : 30
        const reactX = botDifficulty === 'easy' ? CANVAS_W * 0.65 : botDifficulty === 'medium' ? CANVAS_W * 0.55 : CANVAS_W * 0.5

        if (ball.vx > 0 && ball.x > reactX) {
          const timeToReach = Math.max(0, (p.x - ball.x) / ball.vx)
          let predictedY = ball.y + ball.vy * timeToReach
          const tableTop = TY + ball.radius
          const tableBottom = TY + TH - ball.radius
          const range = tableBottom - tableTop
          let py = predictedY - tableTop
          py = ((py % (2 * range)) + 2 * range) % (2 * range)
          if (py > range) py = 2 * range - py
          predictedY = tableTop + py
          predictedY += (Math.random() - 0.5) * botError
          const targetY = predictedY - p.h / 2
          const diff = targetY - p.y
          p.vy = Math.max(-botSpeed, Math.min(botSpeed, diff * 0.15))
          p.vx *= friction
        } else {
          const centerY = TY + TH / 2 - p.h / 2
          const diff = centerY - p.y
          p.vy = Math.max(-botSpeed * 0.3, Math.min(botSpeed * 0.3, diff * 0.03))
          p.vx *= friction
        }
      } else if (useMouse && mouseInside) {
        // Mouse control: smooth follow
        const targetY = mouseY - p.h / 2
        const diff = targetY - p.y
        p.vy = Math.max(-maxSpeed, Math.min(maxSpeed, diff * 0.25))
        p.vx *= friction
      } else {
        // Keyboard: acceleration-based
        let ax = 0, ay = 0
        if (remotePaddle) {
          if (Date.now() - remoteInput.receivedAt < 300) {
            ax = remoteInput.x * accel
            ay = remoteInput.y * accel
          }
        } else {
          if (keys.has(p.up)) ay -= accel
          if (keys.has(p.down)) ay += accel
          if (keys.has(p.left)) ax -= accel
          if (keys.has(p.right)) ax += accel
        }

        p.vx += ax
        p.vy += ay
        p.vx *= friction
        p.vy *= friction

        p.vx = Math.max(-maxSpeed, Math.min(maxSpeed, p.vx))
        p.vy = Math.max(-maxSpeed, Math.min(maxSpeed, p.vy))
      }

      p.x += p.vx
      p.y += p.vy

      // Clamp position
      if (p.x < p.minX) { p.x = p.minX; p.vx = 0 }
      if (p.x > p.maxX) { p.x = p.maxX; p.vx = 0 }
      if (p.y < p.minY) { p.y = p.minY; p.vy = 0 }
      if (p.y > p.maxY) { p.y = p.maxY; p.vy = 0 }
    }
  }

  function scorePoint(team: number) {
    scores[team]++
    playSound(team === 0 ? 320 : 260, 0.35, 'sawtooth', 0.08)
    spawnScoreParticles(ball.x, ball.y, team === 0 ? LEFT_COLOR : RIGHT_COLOR)
    shakeIntensity = 8

    if (scores[team] >= WINNING_SCORE) {
      gameState = 'gameover'
      winner = team
      playSound(500, 0.5, 'sine', 0.12)
      if (gameMode === 'online' && multiplayerRole === 'host') {
        sendOnlineSnapshot('state')
      }
      return
    }

    rallyCount = 0
    servingDirection = team === 0 ? 1 : -1
    ball.x = CANVAS_W / 2
    ball.y = CANVAS_H / 2
    ball.vx = 0
    ball.vy = 0
    ball.trail = []
    serveDelay = SERVE_DELAY_FRAMES
  }

  function spawnHitParticles(x: number, y: number, color: string) {
    for (let i = 0; i < 12; i++) {
      const angle = Math.random() * Math.PI * 2
      const speed = 1 + Math.random() * 4
      particles.push({ x, y, vx: Math.cos(angle) * speed, vy: Math.sin(angle) * speed - 1, life: 30, maxLife: 30, color, size: 2 + Math.random() * 2 })
    }
  }

  function spawnScoreParticles(x: number, y: number, color: string) {
    for (let i = 0; i < 30; i++) {
      const angle = Math.random() * Math.PI * 2
      const speed = 2 + Math.random() * 6
      particles.push({ x, y, vx: Math.cos(angle) * speed, vy: Math.sin(angle) * speed - 2, life: 45, maxLife: 45, color, size: 2 + Math.random() * 3 })
    }
  }

  // ── Drawing ────────────────────────────────────────
  function roundRect(x: number, y: number, w: number, h: number, r: number) {
    ctx.beginPath()
    ctx.moveTo(x + r, y)
    ctx.arcTo(x + w, y, x + w, y + h, r)
    ctx.arcTo(x + w, y + h, x, y + h, r)
    ctx.arcTo(x, y + h, x, y, r)
    ctx.arcTo(x, y, x + w, y, r)
    ctx.closePath()
  }

  function draw() {
    ctx.save()
    ctx.translate(shakeX, shakeY)

    // Background
    const bgGrad = ctx.createRadialGradient(CANVAS_W / 2, CANVAS_H / 2, 80, CANVAS_W / 2, CANVAS_H / 2, 650)
    bgGrad.addColorStop(0, '#15172a')
    bgGrad.addColorStop(1, '#0a0b14')
    ctx.fillStyle = bgGrad
    ctx.fillRect(-10, -10, CANVAS_W + 20, CANVAS_H + 20)

    // Table shadow
    ctx.shadowColor = 'rgba(0,0,0,0.6)'
    ctx.shadowBlur = 25
    ctx.shadowOffsetY = 6

    // Table surface
    const tableGrad = ctx.createLinearGradient(0, TY, 0, TY + TH)
    tableGrad.addColorStop(0, '#1e5631')
    tableGrad.addColorStop(0.5, '#194a29')
    tableGrad.addColorStop(1, '#1e5631')
    ctx.fillStyle = tableGrad
    roundRect(TX, TY, TW, TH, 8)
    ctx.fill()

    ctx.shadowColor = 'transparent'
    ctx.shadowBlur = 0
    ctx.shadowOffsetY = 0

    // Table border
    ctx.strokeStyle = 'rgba(255,255,255,0.12)'
    ctx.lineWidth = 2
    roundRect(TX, TY, TW, TH, 8)
    ctx.stroke()

    // Faint score numbers on table
    ctx.font = 'bold 130px system-ui, sans-serif'
    ctx.textAlign = 'center'
    ctx.textBaseline = 'middle'
    ctx.fillStyle = 'rgba(59, 180, 247, 0.07)'
    ctx.fillText(String(scores[0]), CANVAS_W * 0.25, CANVAS_H / 2)
    ctx.fillStyle = 'rgba(255, 120, 73, 0.07)'
    ctx.fillText(String(scores[1]), CANVAS_W * 0.75, CANVAS_H / 2)

    // Net (vertical, dashed)
    ctx.strokeStyle = 'rgba(255,255,255,0.45)'
    ctx.lineWidth = 2.5
    ctx.setLineDash([8, 6])
    ctx.beginPath()
    ctx.moveTo(NET_X, TY)
    ctx.lineTo(NET_X, TY + TH)
    ctx.stroke()
    ctx.setLineDash([])

    // Net posts
    ctx.fillStyle = 'rgba(200,200,200,0.6)'
    ctx.fillRect(NET_X - 3, TY - 6, 6, 12)
    ctx.fillRect(NET_X - 3, TY + TH - 6, 6, 12)

    // Ball trail
    for (let i = 0; i < ball.trail.length; i++) {
      const t = ball.trail[i]
      const ratio = i / ball.trail.length
      ctx.fillStyle = `rgba(245, 245, 245, ${ratio * 0.25})`
      ctx.beginPath()
      ctx.arc(t.x, t.y, ball.radius * ratio * 0.9, 0, Math.PI * 2)
      ctx.fill()
    }

    // Ball
    if (gameState === 'playing' || gameState === 'gameover') {
      ctx.shadowColor = 'rgba(255,255,255,0.5)'
      ctx.shadowBlur = 14
      ctx.fillStyle = '#f5f5f5'
      ctx.beginPath()
      ctx.arc(ball.x, ball.y, ball.radius, 0, Math.PI * 2)
      ctx.fill()
      ctx.shadowColor = 'transparent'
      ctx.shadowBlur = 0

      // Highlight
      ctx.fillStyle = 'rgba(255,255,255,0.5)'
      ctx.beginPath()
      ctx.arc(ball.x - ball.radius * 0.3, ball.y - ball.radius * 0.3, ball.radius * 0.35, 0, Math.PI * 2)
      ctx.fill()

      // Serve pulse
      if (serveDelay > 0 && gameState === 'playing') {
        const pulse = Math.sin(Date.now() / 180) * 6 + 12
        ctx.strokeStyle = 'rgba(255,255,255,0.25)'
        ctx.lineWidth = 2
        ctx.beginPath()
        ctx.arc(ball.x, ball.y, ball.radius + pulse, 0, Math.PI * 2)
        ctx.stroke()

        // Countdown number
        const secs = Math.ceil(serveDelay / 60)
        ctx.font = 'bold 48px system-ui, sans-serif'
        ctx.textAlign = 'center'
        ctx.textBaseline = 'middle'
        ctx.fillStyle = 'rgba(255,255,255,0.6)'
        ctx.fillText(String(secs), CANVAS_W / 2, TY + 30)
      }
    }

    // Gadgets
    drawGadgets()

    // Particles
    for (const p of particles) {
      ctx.globalAlpha = p.life / p.maxLife
      ctx.fillStyle = p.color
      ctx.beginPath()
      ctx.arc(p.x, p.y, p.size, 0, Math.PI * 2)
      ctx.fill()
    }
    ctx.globalAlpha = 1

    // Paddles
    for (const p of paddles) {
      const color = p.team === 0 ? LEFT_COLOR : RIGHT_COLOR
      const cx = p.x + p.w / 2
      const cy = p.y + p.h / 2

      ctx.save()
      ctx.translate(cx, cy)
      ctx.scale(1, p.squash)

      ctx.shadowColor = color
      ctx.shadowBlur = 16
      ctx.fillStyle = color
      roundRect(-p.w / 2, -p.h / 2, p.w, p.h, 7)
      ctx.fill()
      ctx.shadowColor = 'transparent'
      ctx.shadowBlur = 0

      // Highlight stripe
      ctx.fillStyle = 'rgba(255,255,255,0.25)'
      roundRect(-p.w / 2 + 2, -p.h / 2 + 2, p.w - 4, 8, 3)
      ctx.fill()

      ctx.restore()
    }

    ctx.restore()
  }

  // ── Game loop ──────────────────────────────────────
  function gameLoop() {
    if (gameState === 'playing' && (gameMode !== 'online' || opponentConnected)) {
      if (gameMode === 'online' && multiplayerRole === 'guest') {
        sendOnlineInput()
      } else {
        update()
        const now = Date.now()
        if (
          gameMode === 'online'
          && multiplayerRole === 'host'
          && now - lastSnapshotSentAt >= 50
        ) {
          lastSnapshotSentAt = now
          sendOnlineSnapshot('state')
        }
      }
    }
    draw()
    animationId = requestAnimationFrame(gameLoop)
  }

  // ── Input ──────────────────────────────────────────
  const PREVENT_KEYS = new Set([
    'arrowup', 'arrowdown', 'arrowleft', 'arrowright', ' ',
    'w', 'a', 's', 'd',
  ])

  function handleKeyDown(e: KeyboardEvent) {
    const key = e.key.toLowerCase()
    if (PREVENT_KEYS.has(key)) e.preventDefault()
    keys.add(key)
    if (gameMode === 'online' && multiplayerRole === 'guest') sendOnlineInput(true)
  }

  function handleKeyUp(e: KeyboardEvent) {
    keys.delete(e.key.toLowerCase())
    if (gameMode === 'online' && multiplayerRole === 'guest') sendOnlineInput(true)
  }

  function handleMouseMove(e: MouseEvent) {
    const rect = canvas.getBoundingClientRect()
    const scaleY = CANVAS_H / rect.height
    mouseY = (e.clientY - rect.top) * scaleY
    mouseInside = true
  }

  function handleMouseLeave() {
    mouseInside = false
    if (gameMode === 'online' && multiplayerRole === 'guest') sendOnlineInput(true)
  }

  // ── Lifecycle ──────────────────────────────────────
  function startGame() {
    if (gameMode === 'online') {
      void startOnlineGame()
      return
    }
    initializeGame()
  }

  function initializeGame() {
    initAudio()
    scores = [0, 0]
    rallyCount = 0
    maxRally = 0
    winner = -1
    matchSaved = false
    saveError = ''
    paddles = createPaddles()
    ball = createBall()
    particles = []
    gadgets = []
    exchangesSinceGadget = 0
    giantPaddleTimers = [0, 0]
    curveTimer = 0
    servingDirection = Math.random() < 0.5 ? -1 : 1
    serveDelay = SERVE_DELAY_FRAMES
    keys.clear()
    lastSnapshotSentAt = 0
    savedProgress = null
    gameState = 'playing'
  }

  function resumeSaved() {
    if (!savedProgress) return
    initAudio()
    const saved = savedProgress
    scores = [saved.scores[0], saved.scores[1]]
    rallyCount = saved.rallyCount
    winner = saved.winner
    servingDirection = saved.servingDirection
    paddles = createPaddles()
    ball = createBall()
    particles = []
    serveDelay = SERVE_DELAY_FRAMES
    savedProgress = null
    gameState = 'playing'
  }

  function clearProgress() {
    clearSavedState()
    savedProgress = null
    scores = [0, 0]
    rallyCount = 0
    winner = -1
    gameState = 'menu'
  }

  onMount(() => {
    ctx = canvas.getContext('2d')!
    paddles = createPaddles()
    ball = createBall()

    // Restore saved state: always load settings, offer resume for in-progress games
    const saved = loadState()
    if (saved) {
      leftMouseMode = saved.leftMouseMode
      rightMouseMode = saved.rightMouseMode
      gameMode = saved.gameMode ?? '2p'
      botDifficulty = saved.botDifficulty ?? 'medium'
      if (saved.gameState === 'playing' && (saved.scores[0] > 0 || saved.scores[1] > 0)) {
        savedProgress = saved
      } else if (saved.gameState === 'gameover') {
        scores = [saved.scores[0], saved.scores[1]]
        rallyCount = saved.rallyCount
        maxRally = saved.maxRally ?? 0
        winner = saved.winner
        servingDirection = saved.servingDirection
        gameState = 'gameover'
      }
    }
    initialized = true

    window.addEventListener('keydown', handleKeyDown)
    window.addEventListener('keyup', handleKeyUp)
    window.addEventListener('beforeunload', saveState)
    canvas.addEventListener('mousemove', handleMouseMove)
    canvas.addEventListener('mouseleave', handleMouseLeave)
    gameLoop()

    return () => {
      cancelAnimationFrame(animationId)
      window.removeEventListener('keydown', handleKeyDown)
      window.removeEventListener('keyup', handleKeyUp)
      window.removeEventListener('beforeunload', saveState)
      canvas.removeEventListener('mousemove', handleMouseMove)
      canvas.removeEventListener('mouseleave', handleMouseLeave)
      if (multiplayerChannel && supabase) {
        void supabase.removeChannel(multiplayerChannel)
      }
    }
  })
</script>

<div class="game-container">
  <header class="game-header">
    <h1 class="game-title">Table Tennis 1v1</h1>
    <div class="scoreboard">
      <div class="score-pill team-left" class:active={gameState === 'playing'}>
        <span class="team-label">{gameMode === 'online' ? hostDisplayName.slice(0, 12) || 'Blue' : 'Blue'}</span>
        <span class="score-num">{scores[0]}</span>
      </div>
      <div class="rally-display">
        <span class="rally-label">Rally</span>
        <span class="rally-num">{rallyCount}</span>
      </div>
      <div class="score-pill team-right" class:active={gameState === 'playing'}>
        <span class="score-num">{scores[1]}</span>
        <span class="team-label">
          {gameMode === 'bot' ? 'Bot' : gameMode === 'online' ? guestDisplayName.slice(0, 12) || 'Orange' : 'Orange'}
        </span>
      </div>
    </div>
  </header>

  <div class="canvas-wrapper">
    <canvas
      bind:this={canvas}
      width={CANVAS_W}
      height={CANVAS_H}
      class="game-canvas"
    ></canvas>

    {#if gameMode === 'online' && gameState === 'playing'}
      <div class="connection-banner" class:connection-lost={!opponentConnected}>
        <span>{multiplayerError || (opponentConnected ? 'Online match' : 'Opponent disconnected. Waiting to reconnect…')}</span>
        {#if !opponentConnected && multiplayerRole === 'host'}
          <button onclick={() => gameState = 'menu'}>Room lobby</button>
        {:else}
          <button onclick={leaveOnlineRoom} disabled={multiplayerBusy}>Leave match</button>
        {/if}
      </div>
    {/if}

    {#if gameState === 'menu'}
      <div class="overlay">
        <div class="overlay-card">
          <h2>One on One</h2>
          <p class="subtitle">First to {WINNING_SCORE} points wins</p>
          {#if multiplayerError && gameMode !== 'online'}
            <p class="save-error">{multiplayerError}</p>
          {/if}

          <div class="mode-selector">
            <button class="mode-btn" class:active={gameMode === '2p'} disabled={!!multiplayerRoom} onclick={() => gameMode = '2p'}>2 Players</button>
            <button class="mode-btn" class:active={gameMode === 'bot'} disabled={!!multiplayerRoom} onclick={() => gameMode = 'bot'}>vs Bot</button>
            <button class="mode-btn" class:active={gameMode === 'online'} disabled={!!multiplayerRoom} onclick={() => gameMode = 'online'}>Online</button>
          </div>

          {#if gameMode === 'bot'}
            <div class="difficulty-selector">
              <span class="diff-label">Difficulty:</span>
              <button class="diff-btn" class:active={botDifficulty === 'easy'} onclick={() => botDifficulty = 'easy'}>Easy</button>
              <button class="diff-btn" class:active={botDifficulty === 'medium'} onclick={() => botDifficulty = 'medium'}>Medium</button>
              <button class="diff-btn" class:active={botDifficulty === 'hard'} onclick={() => botDifficulty = 'hard'}>Hard</button>
            </div>
          {/if}

          {#if gameMode === 'online'}
            <div class="online-panel">
              <input
                class="name-input"
                type="text"
                maxlength="24"
                placeholder="Your nickname"
                bind:value={playerName}
                disabled={!!multiplayerRoom}
                aria-label="Your nickname"
              />
              {#if !multiplayerRoom}
                <button class="resume-btn" onclick={createOnlineRoom} disabled={multiplayerBusy}>
                  {multiplayerBusy ? 'Creating room...' : 'Create private room'}
                </button>
                <div class="join-room-row">
                  <input
                    class="name-input room-code-input"
                    type="text"
                    maxlength="8"
                    placeholder="Room code"
                    bind:value={roomCodeToJoin}
                    oninput={() => roomCodeToJoin = roomCodeToJoin.toUpperCase()}
                    aria-label="Room code"
                  />
                  <button class="resume-btn" onclick={joinOnlineRoom} disabled={multiplayerBusy}>
                    {multiplayerBusy ? 'Joining...' : 'Join'}
                  </button>
                </div>
                <p class="bot-info">Create a room and share its code. Players join as guests; no account is needed.</p>
              {:else}
                <p class="room-code-label">Share this room code with your opponent</p>
                <div class="room-code">{multiplayerRoom.code}</div>
                <p class="bot-info">
                  {multiplayerRole === 'host' ? 'You are Blue. Use W A S D.' : 'You are Orange. Use the arrow keys.'}
                </p>
                <label class="toggle-row">
                  <input
                    type="checkbox"
                    checked={multiplayerRole === 'host' ? leftMouseMode : rightMouseMode}
                    onchange={(event) => {
                      if (multiplayerRole === 'host') leftMouseMode = event.currentTarget.checked
                      else rightMouseMode = event.currentTarget.checked
                    }}
                  />
                  <span>Mouse control for your paddle</span>
                </label>
                <p class="room-status" class:connected={opponentConnected}>
                  {multiplayerMessage || 'Waiting for opponent to connect'}
                </p>
                {#if multiplayerRole === 'host'}
                  <button class="start-btn" onclick={startGame} disabled={!opponentConnected || multiplayerBusy}>
                    {multiplayerBusy ? 'Starting...' : 'Start Online Match'}
                  </button>
                {:else}
                  <p class="bot-info">Waiting for the room host to start the match.</p>
                {/if}
                <button class="resume-btn" onclick={leaveOnlineRoom} disabled={multiplayerBusy}>Leave room</button>
              {/if}
              {#if multiplayerError}<p class="save-error">{multiplayerError}</p>{/if}
            </div>
          {:else}
            <div class="controls-grid">
              <div class="team-controls">
                <h3 class="team-heading left">Blue (Left)</h3>
                <div class="player-row">
                  <span class="player-name">Move</span>
                  <div class="keys">
                    <span class="key">W</span>
                    <span class="key">A</span>
                    <span class="key">S</span>
                    <span class="key">D</span>
                  </div>
                </div>
                <label class="toggle-row">
                  <input type="checkbox" bind:checked={leftMouseMode} />
                  <span>Mouse control</span>
                </label>
              </div>
              {#if gameMode === '2p'}
                <div class="team-controls">
                  <h3 class="team-heading right">Orange (Right)</h3>
                  <div class="player-row">
                    <span class="player-name">Move</span>
                    <div class="keys">
                      <span class="key">&#8593;</span>
                      <span class="key">&#8592;</span>
                      <span class="key">&#8595;</span>
                      <span class="key">&#8594;</span>
                    </div>
                  </div>
                  <label class="toggle-row">
                    <input type="checkbox" bind:checked={rightMouseMode} />
                    <span>Mouse control</span>
                  </label>
                </div>
              {:else}
                <div class="team-controls">
                  <h3 class="team-heading right">Orange (Bot)</h3>
                  <p class="bot-info">{botDifficulty === 'easy' ? 'Casual' : botDifficulty === 'medium' ? 'Skilled' : 'Ruthless'} AI opponent</p>
                </div>
              {/if}
            </div>
          {/if}

          <div class="rule-note">
            <strong>Tip:</strong> Move your paddle freely in your half. Hit the ball with the edge of your paddle to angle the shot. Your paddle's movement adds spin to the ball. Watch for glowing power-ups that appear on the table every few hits!
          </div>

          <div class="gadget-legend">
            <div class="gadget-item"><span class="gadget-icon" style="color:#fbbf24">&#9889;</span> Speed Boost</div>
            <div class="gadget-item"><span class="gadget-icon" style="color:#22c55e">&#9733;</span> Giant Paddle</div>
            <div class="gadget-item"><span class="gadget-icon" style="color:#e879f9">&#9737;</span> Curve Ball</div>
          </div>

          {#if gameMode !== 'online'}
            <button class="start-btn" onclick={startGame}>{gameMode === 'bot' ? 'Start vs Bot' : 'Start Match'}</button>
          {/if}
          {#if savedProgress && gameMode !== 'online'}
            <button class="resume-btn" onclick={resumeSaved}>Resume Saved Match ({savedProgress.scores[0]}–{savedProgress.scores[1]})</button>
          {/if}
          <button class="resume-btn" onclick={async () => { await loadLeaderboard(); gameState = 'leaderboard' }}>View Leaderboard</button>
        </div>
      </div>
    {/if}

    {#if gameState === 'gameover'}
      <div class="overlay">
        <div class="overlay-card">
          <h2 class="winner-text" style="color: {winner === 0 ? LEFT_COLOR : RIGHT_COLOR}">
            {winner === 0 ? 'Blue' : gameMode === 'bot' ? 'Bot' : 'Orange'} Wins!
          </h2>
          <p class="final-score">{scores[0]} &ndash; {scores[1]}</p>
          <p class="match-detail">Longest rally: {maxRally}</p>

          {#if gameMode !== 'online' || multiplayerRole === 'host'}
            {#if !matchSaved}
            <div class="save-section">
              <input
                class="name-input"
                type="text"
                maxlength="24"
                placeholder="Enter your name"
                bind:value={playerName}
                onkeydown={(e) => { if (e.key === 'Enter') saveMatchResult() }}
              />
              <button class="start-btn" onclick={saveMatchResult} disabled={savingMatch}>
                {savingMatch ? 'Saving...' : 'Save Score'}
              </button>
              {#if saveError}<p class="save-error">{saveError}</p>{/if}
            </div>
            {:else}
              <p class="saved-confirm">Score saved to leaderboard!</p>
            {/if}
          {:else}
            <p class="bot-info">The room host can save this match to the leaderboard.</p>
          {/if}

          {#if gameMode !== 'online' || multiplayerRole === 'host'}
            <button class="start-btn" onclick={startGame} disabled={gameMode === 'online' && (!opponentConnected || multiplayerBusy)}>
              {multiplayerBusy ? 'Starting...' : 'Play Again'}
            </button>
          {:else}
            <p class="bot-info">Waiting for the host to start a rematch.</p>
          {/if}
          <button class="resume-btn" onclick={async () => { await loadLeaderboard(); gameState = 'leaderboard' }}>View Leaderboard</button>
          {#if gameMode === 'online'}
            <button class="resume-btn" onclick={leaveOnlineRoom} disabled={multiplayerBusy}>Leave online room</button>
          {:else}
            <button class="resume-btn" onclick={clearProgress}>Clear Saved Progress</button>
          {/if}
        </div>
      </div>
    {/if}

    {#if gameState === 'leaderboard'}
      <div class="overlay">
        <div class="overlay-card leaderboard-card">
          <h2>Leaderboard</h2>
          <p class="subtitle">Most recent matches</p>

          {#if loadingLeaderboard}
            <p class="empty-state">Loading...</p>
          {:else if leaderboardError}
            <p class="save-error">{leaderboardError}</p>
          {:else if leaderboard.length === 0}
            <p class="empty-state">No matches recorded yet. Be the first!</p>
          {:else}
            <div class="leaderboard-list">
              {#each leaderboard as entry, i}
                <div class="leaderboard-row">
                  <span class="lb-rank">{i + 1}</span>
                  <span class="lb-name">{entry.player_name}</span>
                  <span class="lb-score">
                    <span style="color: {LEFT_COLOR}">{entry.left_score}</span>
                    &ndash;
                    <span style="color: {RIGHT_COLOR}">{entry.right_score}</span>
                  </span>
                  <span class="lb-winner" style="color: {entry.winner === 0 ? LEFT_COLOR : RIGHT_COLOR}">
                    {entry.winner === 0 ? 'Blue' : 'Orange'}
                  </span>
                  <span class="lb-rally">Rally {entry.longest_rally}</span>
                </div>
              {/each}
            </div>
          {/if}

          <button class="start-btn" onclick={() => gameState = 'menu'}>Back to Menu</button>
        </div>
      </div>
    {/if}
  </div>

  <footer class="legend">
    <div class="legend-team left">
      <span class="legend-dot" style="background: {LEFT_COLOR}"></span>
      <span class="legend-labels">
        {gameMode === 'online' ? multiplayerRole === 'host' ? 'You' : 'Host' : leftMouseMode ? 'Mouse' : 'W A S D'}
      </span>
    </div>
    <div class="legend-team right">
      <span class="legend-labels">
        {gameMode === 'online'
          ? multiplayerRole === 'host' ? 'Opponent' : 'You'
          : gameMode === 'bot' ? 'Bot' : rightMouseMode ? 'Mouse' : '&#8593; &#8592; &#8595; &#8594;'}
      </span>
      <span class="legend-dot" style="background: {RIGHT_COLOR}"></span>
    </div>
  </footer>
</div>

<style>
  .game-container {
    max-width: 940px;
    margin: 0 auto;
    padding: 20px 16px 32px;
    display: flex;
    flex-direction: column;
    gap: 16px;
  }

  .game-header {
    display: flex;
    flex-direction: column;
    gap: 14px;
    align-items: center;
  }

  .game-title {
    margin: 0;
    font-size: 30px;
    font-weight: 700;
    color: #e8eaf0;
    letter-spacing: -0.5px;
  }

  .scoreboard {
    display: flex;
    align-items: center;
    gap: 16px;
    width: 100%;
    justify-content: center;
  }

  .score-pill {
    display: flex;
    align-items: center;
    gap: 10px;
    padding: 8px 20px;
    border-radius: 12px;
    background: rgba(255, 255, 255, 0.04);
    border: 2px solid transparent;
    transition: border-color 0.3s;
  }

  .score-pill.team-left { border-color: rgba(59, 180, 247, 0.15); }
  .score-pill.team-right { border-color: rgba(255, 120, 73, 0.15); }
  .score-pill.active.team-left { border-color: rgba(59, 180, 247, 0.5); }
  .score-pill.active.team-right { border-color: rgba(255, 120, 73, 0.5); }

  .team-label {
    font-size: 14px;
    color: #9ca3af;
    font-weight: 500;
  }

  .score-num {
    font-size: 28px;
    font-weight: 700;
    font-variant-numeric: tabular-nums;
  }

  .team-left .score-num { color: #3bb4f7; }
  .team-right .score-num { color: #ff7849; }

  .rally-display {
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 2px;
  }

  .rally-label {
    font-size: 11px;
    text-transform: uppercase;
    letter-spacing: 1px;
    color: #6b7280;
  }

  .rally-num {
    font-size: 20px;
    font-weight: 600;
    color: #d1d5db;
    font-variant-numeric: tabular-nums;
  }

  .canvas-wrapper {
    position: relative;
    width: 100%;
    aspect-ratio: 3 / 2;
    border-radius: 14px;
    overflow: hidden;
    box-shadow: 0 20px 60px rgba(0, 0, 0, 0.5);
  }

  .game-canvas {
    display: block;
    width: 100%;
    height: 100%;
  }

  .overlay {
    position: absolute;
    inset: 0;
    display: flex;
    align-items: flex-start;
    justify-content: center;
    background: rgba(10, 11, 20, 0.82);
    backdrop-filter: blur(6px);
    padding: 20px;
    overflow-y: auto;
  }

  .connection-banner {
    position: absolute;
    z-index: 1;
    display: flex;
    align-items: center;
    gap: 10px;
    top: 14px;
    left: 50%;
    transform: translateX(-50%);
    max-width: calc(100% - 24px);
    padding: 8px 14px;
    border: 1px solid rgba(251, 191, 36, 0.4);
    border-radius: 8px;
    background: rgba(15, 23, 42, 0.9);
    color: #fbbf24;
    font-size: 13px;
    text-align: center;
  }

  .connection-banner.connection-lost {
    border-color: rgba(251, 191, 36, 0.4);
    color: #fbbf24;
  }

  .connection-banner button {
    padding: 5px 9px;
    border: 1px solid rgba(255, 255, 255, 0.2);
    border-radius: 6px;
    background: transparent;
    color: #e8eaf0;
    cursor: pointer;
    white-space: nowrap;
  }

  .connection-banner button:disabled {
    cursor: not-allowed;
    opacity: 0.55;
  }
  .overlay-card {
    text-align: center;
    max-width: 520px;
    width: 100%;
    margin: auto 0;
  }

  .overlay-card h2 {
    margin: 0 0 6px;
    font-size: 32px;
    color: #e8eaf0;
    font-weight: 700;
  }

  .subtitle {
    color: #9ca3af;
    font-size: 16px;
    margin: 0 0 24px;
  }

  .winner-text {
    font-size: 40px !important;
    font-weight: 800 !important;
    margin: 0 0 8px !important;
  }

  .final-score {
    font-size: 28px;
    color: #d1d5db;
    font-weight: 600;
    margin: 0 0 28px;
    font-variant-numeric: tabular-nums;
  }

  .controls-grid {
    display: grid;
    grid-template-columns: 1fr 1fr;
    gap: 24px;
    margin-bottom: 20px;
  }

  .online-panel {
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 10px;
    margin-bottom: 20px;
  }

  .online-panel .name-input {
    margin: 0;
  }

  .join-room-row {
    display: flex;
    align-items: center;
    gap: 8px;
    width: 100%;
    max-width: 360px;
  }

  .join-room-row .room-code-input {
    flex: 1;
    min-width: 0;
    text-transform: uppercase;
  }

  .join-room-row .resume-btn {
    margin: 0;
    padding: 10px 20px;
  }

  .room-code-label {
    margin: 8px 0 0;
    color: #9ca3af;
    font-size: 14px;
  }

  .room-code {
    padding: 8px 18px;
    border: 1px solid rgba(59, 180, 247, 0.35);
    border-radius: 10px;
    background: rgba(59, 180, 247, 0.08);
    color: #e8eaf0;
    font-family: ui-monospace, monospace;
    font-size: 25px;
    font-weight: 700;
    letter-spacing: 5px;
  }

  .room-status {
    margin: 2px 0;
    color: #fbbf24;
    font-size: 14px;
  }

  .room-status.connected {
    color: #22c55e;
  }

  .mode-btn:disabled,
  .start-btn:disabled,
  .resume-btn:disabled {
    cursor: not-allowed;
    opacity: 0.55;
    transform: none;
    box-shadow: none;
  }

  @media (max-width: 560px) {
    .controls-grid { grid-template-columns: 1fr; }
  }

  .team-controls {
    display: flex;
    flex-direction: column;
    align-items: center;
    gap: 10px;
  }

  .team-heading {
    font-size: 15px;
    font-weight: 600;
    margin: 0;
  }

  .team-heading.left { color: #3bb4f7; }
  .team-heading.right { color: #ff784f; }

  .player-row {
    display: flex;
    align-items: center;
    gap: 10px;
  }

  .player-name {
    font-size: 13px;
    color: #9ca3af;
    font-weight: 600;
    min-width: 40px;
    text-align: right;
  }

  .keys {
    display: flex;
    gap: 4px;
  }

  .key {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    min-width: 26px;
    height: 26px;
    padding: 0 5px;
    border-radius: 5px;
    background: rgba(255, 255, 255, 0.08);
    border: 1px solid rgba(255, 255, 255, 0.15);
    font-size: 13px;
    font-family: ui-monospace, monospace;
    color: #d1d5db;
  }

  .toggle-row {
    display: flex;
    align-items: center;
    gap: 6px;
    font-size: 13px;
    color: #9ca3af;
    cursor: pointer;
  }

  .toggle-row input {
    cursor: pointer;
    accent-color: #3bb4f7;
  }

  .rule-note {
    font-size: 13px;
    color: #9ca3af;
    line-height: 1.5;
    padding: 12px 16px;
    border-radius: 8px;
    background: rgba(255, 255, 255, 0.04);
    margin-bottom: 24px;
  }

  .rule-note strong { color: #d1d5db; }

  .gadget-legend {
    display: flex;
    justify-content: center;
    gap: 20px;
    margin-bottom: 24px;
    flex-wrap: wrap;
  }

  .gadget-item {
    display: flex;
    align-items: center;
    gap: 6px;
    font-size: 13px;
    color: #9ca3af;
  }

  .gadget-icon {
    font-size: 18px;
    line-height: 1;
  }

  .mode-selector {
    display: flex;
    gap: 10px;
    justify-content: center;
    margin-bottom: 20px;
  }

  .mode-btn {
    padding: 10px 24px;
    font-size: 15px;
    font-weight: 600;
    color: #9ca3af;
    background: rgba(255, 255, 255, 0.04);
    border: 2px solid rgba(255, 255, 255, 0.1);
    border-radius: 10px;
    cursor: pointer;
    transition: border-color 0.2s, color 0.2s, background 0.2s;
  }

  .mode-btn.active {
    color: #e8eaf0;
    border-color: rgba(59, 180, 247, 0.5);
    background: rgba(59, 180, 247, 0.08);
  }

  .difficulty-selector {
    display: flex;
    align-items: center;
    gap: 8px;
    justify-content: center;
    margin-bottom: 20px;
  }

  .diff-label {
    font-size: 14px;
    color: #9ca3af;
    font-weight: 500;
  }

  .diff-btn {
    padding: 6px 16px;
    font-size: 14px;
    font-weight: 500;
    color: #9ca3af;
    background: rgba(255, 255, 255, 0.04);
    border: 1px solid rgba(255, 255, 255, 0.1);
    border-radius: 8px;
    cursor: pointer;
    transition: border-color 0.2s, color 0.2s;
  }

  .diff-btn.active {
    color: #ff7849;
    border-color: rgba(255, 120, 73, 0.5);
  }

  .bot-info {
    font-size: 13px;
    color: #9ca3af;
    margin: 0;
  }

  .start-btn {
    padding: 14px 40px;
    font-size: 18px;
    font-weight: 600;
    color: #fff;
    background: linear-gradient(135deg, #3bb4f7, #2563eb);
    border: none;
    border-radius: 10px;
    cursor: pointer;
    transition: transform 0.15s, box-shadow 0.2s;
    box-shadow: 0 4px 20px rgba(59, 180, 247, 0.3);
  }

  .start-btn:hover {
    transform: translateY(-2px);
    box-shadow: 0 6px 28px rgba(59, 180, 247, 0.45);
  }

  .start-btn:active { transform: translateY(0); }

  .resume-btn {
    display: block;
    margin: 14px auto 0;
    padding: 10px 28px;
    font-size: 15px;
    font-weight: 500;
    color: #9ca3af;
    background: transparent;
    border: 1px solid rgba(255, 255, 255, 0.15);
    border-radius: 10px;
    cursor: pointer;
    transition: border-color 0.2s, color 0.2s;
  }

  .resume-btn:hover {
    border-color: rgba(59, 180, 247, 0.4);
    color: #d1d5db;
  }

  .legend {
    display: flex;
    justify-content: space-between;
    align-items: center;
    padding: 12px 20px;
    border-radius: 10px;
    background: rgba(255, 255, 255, 0.03);
    flex-wrap: wrap;
    gap: 12px;
  }

  .legend-team {
    display: flex;
    align-items: center;
    gap: 8px;
  }

  .legend-dot {
    width: 10px;
    height: 10px;
    border-radius: 50%;
    flex-shrink: 0;
  }

  .legend-labels {
    font-size: 13px;
    color: #9ca3af;
    font-family: ui-monospace, monospace;
  }

  .match-detail {
    font-size: 15px;
    color: #9ca3af;
    margin: 0 0 20px;
  }

  .save-section {
    margin-bottom: 20px;
    display: flex;
    flex-direction: column;
    gap: 10px;
    align-items: center;
  }

  .name-input {
    width: 100%;
    max-width: 280px;
    padding: 12px 16px;
    font-size: 16px;
    color: #e8eaf0;
    background: rgba(255, 255, 255, 0.06);
    border: 2px solid rgba(255, 255, 255, 0.15);
    border-radius: 10px;
    outline: none;
    transition: border-color 0.2s;
    box-sizing: border-box;
  }

  .name-input:focus {
    border-color: rgba(59, 180, 247, 0.5);
  }

  .name-input::placeholder {
    color: #6b7280;
  }

  .save-error {
    color: #ef4444;
    font-size: 14px;
    margin: 4px 0 0;
  }

  .saved-confirm {
    color: #22c55e;
    font-size: 15px;
    font-weight: 500;
    margin: 0 0 20px;
  }

  .leaderboard-card {
    max-width: 580px;
  }

  .leaderboard-list {
    display: flex;
    flex-direction: column;
    gap: 8px;
    margin-bottom: 24px;
    max-height: 360px;
    overflow-y: auto;
  }

  .leaderboard-row {
    display: flex;
    align-items: center;
    gap: 12px;
    padding: 10px 14px;
    border-radius: 10px;
    background: rgba(255, 255, 255, 0.04);
    font-size: 14px;
  }

  .lb-rank {
    width: 24px;
    text-align: center;
    font-weight: 700;
    color: #6b7280;
    flex-shrink: 0;
  }

  .lb-name {
    flex: 1;
    text-align: left;
    color: #d1d5db;
    font-weight: 500;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .lb-score {
    font-variant-numeric: tabular-nums;
    font-weight: 600;
    flex-shrink: 0;
  }

  .lb-winner {
    font-size: 13px;
    font-weight: 500;
    flex-shrink: 0;
  }

  .lb-rally {
    font-size: 12px;
    color: #6b7280;
    flex-shrink: 0;
    white-space: nowrap;
  }

  .empty-state {
    color: #6b7280;
    font-size: 15px;
    margin: 20px 0 24px;
  }

  .start-btn:disabled {
    opacity: 0.6;
    cursor: not-allowed;
  }
</style>
