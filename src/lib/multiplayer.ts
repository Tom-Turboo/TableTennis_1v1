import type { RealtimeChannel } from '@supabase/supabase-js'
import { requireSupabase } from './supabase'

export interface GameRoom {
  id: string
  code: string
  host_id: string
  guest_id: string | null
  status: 'waiting' | 'playing'
}

export type RoomRole = 'host' | 'guest'
export type RoomEvent = 'input' | 'start' | 'state'

export interface RoomPresence {
  user_id: string
  display_name: string
}

export interface RoomCallbacks {
  onInput: (payload: unknown) => void
  onStart: (payload: unknown) => void
  onState: (payload: unknown) => void
  onPresenceChange: (users: RoomPresence[]) => void
  onStatus: (status: string, error?: Error) => void
}

const ROOM_CODE_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'

export function generateRoomCode(): string {
  const bytes = new Uint8Array(8)
  crypto.getRandomValues(bytes)
  return Array.from(bytes, (byte) => ROOM_CODE_ALPHABET[byte % ROOM_CODE_ALPHABET.length]).join('')
}

export async function ensureUserId(): Promise<string> {
  const client = requireSupabase()
  const { data: sessionData, error: sessionError } = await client.auth.getSession()
  if (sessionError) throw sessionError
  if (sessionData.session?.user) return sessionData.session.user.id

  const { data, error } = await client.auth.signInAnonymously()
  if (error) throw error
  if (!data.user) throw new Error('Supabase did not return an anonymous user.')
  return data.user.id
}

function parseRoom(data: unknown): GameRoom {
  if (
    typeof data !== 'object'
    || data === null
    || !('id' in data)
    || !('code' in data)
    || !('host_id' in data)
    || !('guest_id' in data)
    || !('status' in data)
    || typeof data.id !== 'string'
    || typeof data.code !== 'string'
    || typeof data.host_id !== 'string'
    || (data.guest_id !== null && typeof data.guest_id !== 'string')
    || (data.status !== 'waiting' && data.status !== 'playing')
  ) {
    throw new Error('Supabase returned an invalid game room.')
  }

  return {
    id: data.id,
    code: data.code,
    host_id: data.host_id,
    guest_id: data.guest_id,
    status: data.status,
  }
}

export async function createRoom(code: string): Promise<GameRoom> {
  const { data, error } = await requireSupabase().rpc('create_game_room', { p_code: code })
  if (error) throw error
  return parseRoom(data)
}

export async function joinRoom(code: string): Promise<GameRoom> {
  const { data, error } = await requireSupabase().rpc('join_game_room', { p_code: code })
  if (error) throw error
  return parseRoom(data)
}

export async function startRoom(roomId: string): Promise<void> {
  const { error } = await requireSupabase().rpc('start_game_room', { p_room_id: roomId })
  if (error) throw error
}

export async function leaveRoom(roomId: string): Promise<void> {
  const { error } = await requireSupabase().rpc('leave_game_room', { p_room_id: roomId })
  if (error) throw error
}

export function subscribeToRoom(
  room: GameRoom,
  userId: string,
  displayName: string,
  callbacks: RoomCallbacks,
): RealtimeChannel {
  const channel = requireSupabase().channel(`table-tennis:${room.id}`, {
    config: {
      private: true,
      presence: { key: userId },
    },
  })

  channel
    .on('broadcast', { event: 'input' }, callbacks.onInput)
    .on('broadcast', { event: 'start' }, callbacks.onStart)
    .on('broadcast', { event: 'state' }, callbacks.onState)
    .on('presence', { event: 'sync' }, () => {
      const state = channel.presenceState<{ user_id: string; display_name: string }>()
      const users = Object.values(state).flatMap((presences) => presences
        .filter((presence) => typeof presence.user_id === 'string' && typeof presence.display_name === 'string')
        .map((presence) => ({ user_id: presence.user_id, display_name: presence.display_name })))
      callbacks.onPresenceChange(users)
    })
    .subscribe((status, error) => {
      callbacks.onStatus(status, error)
      if (status === 'SUBSCRIBED') {
        void channel.track({ user_id: userId, display_name: displayName }).then((result) => {
          if (result !== 'ok') {
            callbacks.onStatus('PRESENCE_ERROR', new Error(`Could not publish presence: ${result}`))
          }
        }).catch((error: unknown) => {
          callbacks.onStatus(
            'PRESENCE_ERROR',
            error instanceof Error ? error : new Error(String(error)),
          )
        })
      }
    })

  return channel
}

export async function broadcastRoomEvent(
  channel: RealtimeChannel,
  event: RoomEvent,
  payload: object,
): Promise<void> {
  const result = await channel.send({ type: 'broadcast', event, payload })
  if (result !== 'ok') throw new Error(`Could not send game update: ${result}`)
}

export async function removeRoomChannel(channel: RealtimeChannel): Promise<void> {
  const result = await requireSupabase().removeChannel(channel)
  if (result !== 'ok') throw new Error(`Could not disconnect from the game room: ${result}`)
}
