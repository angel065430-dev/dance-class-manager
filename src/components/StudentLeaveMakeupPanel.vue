<script setup lang="ts">
import { computed, nextTick, onMounted, ref } from 'vue'
import MakeupCopayPayment from '@/components/MakeupCopayPayment.vue'
import SessionDoorCode from '@/components/SessionDoorCode.vue'
import {
  cancelSessionMakeup,
  fetchMyLeaveMakeup,
  reserveSessionMakeup,
  submitSessionLeave,
  withdrawSessionLeave,
  type LeaveMakeupScope,
  type LeaveSession,
  type MakeupBooking,
  type MakeupSession,
} from '@/services/leaveMakeup'

const props = defineProps<{
  mode: 'leave' | 'makeup' | null
  doorCodeVenueIds: string[]
  sessionEndTimes: Record<string, string>
  classTitles: Record<string, string>
  classIdsBySession: Record<string, string>
}>()
const emit = defineEmits<{ leaveSessions: [sessionIds: string[]] }>()

const scopes = ref<LeaveMakeupScope[]>([])
const leaveGroups = computed(() => {
  const groups = new Map<string, { title: string; sessions: LeaveSession[] }>()
  for (const scope of scopes.value) {
    for (const session of scope.leaves) {
      // Keep the leave record visible even when its class is no longer public.
      const classId = props.classIdsBySession[session.session_id]
      const key = classId ?? session.session_id
      const group = groups.get(key) ?? {
        title: props.classTitles[classId] ?? session.class_name,
        sessions: [],
      }
      group.sessions.push(session)
      groups.set(key, group)
    }
  }
  for (const group of groups.values()) {
    group.sessions.sort((a, b) => Date.parse(a.start_at) - Date.parse(b.start_at))
  }
  return groups
})
const busy = ref(false)
const feedback = ref('')
const error = ref('')
const pendingLeave = ref<LeaveSession | null>(null)
const leaveAction = ref<'submit' | 'withdraw'>('submit')
const leaveDialog = ref<HTMLDialogElement | null>(null)
const requestKeys = new Map<string, string>()
const leaveRequestKeys = new Map<string, string>()
const taipeiTime = new Intl.DateTimeFormat('zh-TW', {
  timeZone: 'Asia/Taipei',
  dateStyle: 'medium',
  timeStyle: 'short',
  hourCycle: 'h23',
})

const bookingLabels = { reserved: '已預約', cancelled: '已取消', used: '已使用' }
const actionErrors: Record<string, string> = {
  term_leave_closed: '已過請假截止時間。',
  makeup_reservation_closed: '已過補課預約截止時間。',
  makeup_booking_disabled: '此教室尚未開放補課預約。',
  makeup_copay_not_available: '這堂的有效點數或補差額資格已有變動，請重新確認。',
  makeup_cancellation_closed: '已過補課取消截止時間。',
  session_capacity_full: '這堂課剛好額滿，未扣點。',
  insufficient_makeup_points: '同場地且在這堂補課日期仍有效的點數不足。',
  leave_points_already_spent: '這筆請假點數尚未全數退回，不能取消請假。',
  leave_already_withdrawn: '這筆請假已取消，請重新操作。',
  student_already_has_session_seat: '你已經有這堂課的座位。',
  session_not_available: '這堂課目前無法操作。',
  active_term_registration_required: '這堂課目前沒有你的有效期課報名。',
}

function formatTime(value: string) {
  return taipeiTime.format(new Date(value))
}

function groupMakeupSessions(sessions: MakeupSession[]) {
  const groups = new Map<string, { title: string; sessions: MakeupSession[] }>()
  for (const session of [...sessions].sort((a, b) => Date.parse(a.start_at) - Date.parse(b.start_at))) {
    const key = session.class_id ?? props.classIdsBySession[session.session_id] ?? session.session_id
    const title = session.class_code
      ? `${session.class_code}｜${session.class_name}`
      : (props.classTitles[key] ?? session.class_name)
    const group = groups.get(key) ?? { title, sessions: [] }
    group.sessions.push(session)
    groups.set(key, group)
  }
  return groups
}

const copayLabels = {
  unpaid: '補差額 NT$150 待付款',
  paid: '補差額 NT$150 已收款',
  cancelled: '補差額已取消，無需付款。',
  refund_due: '補差額 NT$150 待老師退款',
  refunded: '補差額 NT$150 已退款',
}

function canUseCopay(session: MakeupSession) {
  return session.venue_allows_copay && session.eligible_points > 0
    && session.points - session.eligible_points === 0.5
}

function makeupButtonLabel(session: MakeupSession, availablePoints: number) {
  if (session.seats < 1) return '已額滿'
  if (session.eligible_points >= session.points) return '預約補課'
  if (canUseCopay(session)) return '補差額 NT$150 並預約'
  return availablePoints >= session.points ? '此堂上課日超過點數有效期限' : '此堂有效點數不足'
}

async function refresh() {
  try {
    scopes.value = await fetchMyLeaveMakeup()
    emit('leaveSessions', scopes.value.flatMap((scope) =>
      scope.leaves.filter((session) => session.granted_points !== null).map((session) => session.session_id),
    ))
  } catch {
    error.value ||= '請假與補課資料載入失敗，請重新整理後再試。'
  }
}

async function run(action: () => Promise<string>) {
  if (busy.value) return
  busy.value = true
  feedback.value = ''
  error.value = ''
  try {
    feedback.value = await action()
  } catch (cause) {
    const message =
      typeof cause === 'object' && cause !== null && 'message' in cause ? String(cause.message) : ''
    error.value = actionErrors[message] ?? '操作未能確認，請查看最新狀態後再試。'
  } finally {
    await refresh()
    busy.value = false
  }
}

async function reviewLeave(session: LeaveSession, action: 'submit' | 'withdraw' = 'submit') {
  if (busy.value || (action === 'withdraw' && (session.grant_id === null || session.granted_points === null))) return
  leaveAction.value = action
  pendingLeave.value = session
  await nextTick()
  leaveDialog.value?.showModal()
}

function closeLeaveDialog() {
  leaveDialog.value?.close()
  pendingLeave.value = null
}

function confirmLeave() {
  const session = pendingLeave.value
  if (!session || busy.value) return
  closeLeaveDialog()
  if (leaveAction.value === 'withdraw') return withdrawLeave(session)
  return run(async () => {
    const key = leaveRequestKeys.get(session.session_id) ?? crypto.randomUUID()
    leaveRequestKeys.set(session.session_id, key)
    const result = await submitSessionLeave(session.session_id, key)
    return `請假成功，取得 ${result.points} 點。`
  })
}

function withdrawLeave(session: LeaveSession) {
  const grantId = session.grant_id
  if (grantId === null) return
  return run(async () => {
    await withdrawSessionLeave(grantId)
    leaveRequestKeys.delete(session.session_id)
    return '已取消請假，並收回這筆補課點數。'
  })
}

async function reserve(session: MakeupSession) {
  const copay = canUseCopay(session) === true
  if (copay && !window.confirm(
    `這堂會扣除 ${session.eligible_points} 點，另需付 NT$150。確定預約？`,
  )) return
  let bookingId: string | undefined
  await run(async () => {
    const key = requestKeys.get(session.session_id) ?? crypto.randomUUID()
    requestKeys.set(session.session_id, key)
    bookingId = await reserveSessionMakeup(session.session_id, key, copay)
    return '補課預約成功。'
  })
  if (copay && bookingId) {
    await nextTick()
    const payment = document.getElementById(`makeup-copay-${bookingId}`)
    payment?.scrollIntoView({ block: 'center' })
    payment?.focus({ preventScroll: true })
  }
}

function cancel(booking: MakeupBooking) {
  return run(async () => {
    await cancelSessionMakeup(booking.id)
    // A new reservation after cancellation needs a new idempotency key.
    requestKeys.delete(booking.class_session_id)
    return `補課已取消，已退回 ${booking.points} 點。`
  })
}

onMounted(refresh)
</script>

<template>
  <section v-if="mode" class="mt-6 space-y-3" aria-labelledby="leave-makeup-title">
    <h2 id="leave-makeup-title" class="text-lg font-bold text-gray-900">
      {{ mode === 'leave' ? '期課堂次請假' : '補課' }}
    </h2>
    <p v-if="feedback" role="status" class="text-sm text-green-800">{{ feedback }}</p>
    <p v-if="error" role="alert" class="text-sm text-red-700">{{ error }}</p>

    <template v-if="mode === 'leave'">
      <p v-if="!leaveGroups.size && !error" class="text-sm text-gray-600">目前沒有請假堂次。</p>
      <details
        v-for="[classId, group] in leaveGroups"
        :key="classId"
        class="rounded border border-gray-200 bg-white p-4"
      >
        <summary class="cursor-pointer py-2 font-medium">{{ group.title }}</summary>
        <ul class="divide-y divide-gray-200">
          <li
            v-for="session in group.sessions"
            :key="session.session_id"
            class="space-y-1 py-3 text-sm"
          >
            <p class="font-medium">{{ formatTime(session.start_at) }}</p>
            <p class="text-gray-600">請假截止 {{ formatTime(session.cutoff) }}</p>
            <p v-if="session.granted_points !== null" class="text-green-800">
              已請假，取得 {{ session.granted_points }} 點
              <span v-if="session.expires_on">・須於 {{ session.expires_on }}（含）完成補課</span>
            </p>
            <button
              v-else-if="session.can_leave"
              type="button"
              :disabled="busy"
              class="min-h-11 rounded border border-gray-300 px-4 disabled:opacity-50"
              @click="reviewLeave(session)"
            >
              請假
            </button>
            <p v-else class="text-gray-600">目前無法請假</p>
            <button v-if="session.can_withdraw" type="button" :disabled="busy"
              class="min-h-11 rounded border border-gray-300 px-4 disabled:opacity-50" @click="reviewLeave(session, 'withdraw')">
              取消請假
            </button>
          </li>
        </ul>
      </details>

    </template>
    <template v-else>
      <p v-if="!scopes.length && !error" class="text-sm text-gray-600">目前沒有可顯示的堂次。</p>
      <article
        v-for="scope in scopes"
        :key="`${scope.venue_id}:${scope.term_id}`"
        class="space-y-3 rounded border border-gray-200 bg-white p-4"
      >
        <h3 class="font-semibold">{{ scope.venue_name }}・{{ scope.term_name }}</h3>
        <div class="flex flex-wrap items-baseline gap-x-3 gap-y-1 text-sm">
          <p>本場地可用點數 <strong>{{ scope.available_points }} 點</strong></p>
          <ul v-if="scope.point_expiries?.length" class="flex flex-wrap gap-x-3 text-gray-600">
            <li v-for="batch in scope.point_expiries" :key="batch.expires_on ?? 'no-expiry'">
              {{ batch.points }} 點・{{ batch.expires_on ? `到期日 ${batch.expires_on}（含）` : '無到期日' }}
            </li>
          </ul>
        </div>
        <section>
          <h4 class="py-2 font-medium">我的補課</h4>
          <p v-if="!scope.bookings.length" class="text-sm text-gray-600">目前沒有補課紀錄。</p>
          <ul class="divide-y divide-gray-200">
            <li v-for="booking in scope.bookings" :key="booking.id" class="space-y-1 py-3 text-sm">
              <p class="font-medium">
                {{ booking.class_name }}・{{ formatTime(booking.start_at) }}
              </p>
              <p>{{ bookingLabels[booking.status] }}・{{ booking.points }} 點</p>
              <p v-if="booking.copay_status">{{ booking.copay_expired ? '逾期未回報，已取消預約並退回點數。' : copayLabels[booking.copay_status] }}</p>
              <MakeupCopayPayment
                v-if="booking.copay_status === 'unpaid'"
                :id="`makeup-copay-${booking.id}`"
                tabindex="-1"
                :booking="booking"
                :venue-id="scope.venue_id"
                :disabled="busy"
                @reported="refresh"
              />
              <SessionDoorCode
                v-if="booking.status !== 'cancelled' && doorCodeVenueIds.includes(scope.venue_id)"
                :session-id="booking.class_session_id"
              />
              <p class="text-gray-600">取消截止 {{ formatTime(booking.cutoff) }}</p>
              <p v-if="booking.status !== 'cancelled'" class="text-gray-600">
                逾時未取消且當天未到，視同已補課，點數不予退回
              </p>
              <button
                v-if="booking.status === 'reserved'"
                type="button"
                :disabled="busy"
                class="min-h-11 rounded border border-gray-300 px-4 disabled:opacity-50"
                @click="cancel(booking)"
              >
                取消補課
              </button>
            </li>
          </ul>
        </section>

        <section v-if="scope.makeup_booking_enabled">
          <h4 class="py-2 font-medium">可預約堂次</h4>
          <p v-if="!scope.candidates.length" class="py-2 text-sm text-gray-600">
            目前沒有可選的堂次。
          </p>
          <details
            v-for="[classId, group] in groupMakeupSessions(scope.candidates)"
            :key="classId"
            class="mt-2 rounded border border-gray-200 bg-white px-4 py-2"
          >
            <summary class="cursor-pointer py-2 font-medium">{{ group.title }}</summary>
            <ul class="divide-y divide-gray-200">
            <li
              v-for="session in group.sessions"
              :key="session.session_id"
              class="space-y-1 py-3 text-sm"
            >
              <p class="font-medium">
                {{ formatTime(session.start_at) }}
              </p>
              <p>需 {{ session.points }} 點・剩餘 {{ session.seats }} 席</p>
              <p class="text-gray-600">預約／取消截止 {{ formatTime(session.cutoff) }}</p>
              <button
                type="button"
                :disabled="busy || session.seats < 1 || (session.eligible_points < session.points && !canUseCopay(session))"
                class="min-h-11 rounded border border-gray-300 px-4 disabled:opacity-50"
                @click="reserve(session)"
              >
                {{ makeupButtonLabel(session, scope.available_points) }}
              </button>
            </li>
            </ul>
          </details>
        </section>
        <p v-else class="text-sm text-gray-600">此教室尚未開放補課預約。</p>
      </article>
    </template>
    <dialog
      v-if="pendingLeave"
      ref="leaveDialog"
      aria-labelledby="leave-confirm-title"
      class="m-auto w-[calc(100%-2rem)] max-w-md rounded-xl border border-gray-200 bg-white p-5 text-gray-900 shadow-xl backdrop:bg-black/40"
      @cancel.prevent="closeLeaveDialog"
    >
      <form class="space-y-3" @submit.prevent="confirmLeave">
        <h3 id="leave-confirm-title" class="text-lg font-bold">
          {{ leaveAction === 'withdraw' ? '確認取消請假' : '確認請假' }}
        </h3>
        <p class="font-medium">
          {{ leaveAction === 'withdraw'
            ? (classTitles[classIdsBySession[pendingLeave.session_id]] ?? pendingLeave.class_name)
            : pendingLeave.class_name }}
        </p>
        <p class="text-sm">
          上課時間 {{ formatTime(pendingLeave.start_at) }}
          <template v-if="sessionEndTimes[pendingLeave.session_id]">
            至 {{ formatTime(sessionEndTimes[pendingLeave.session_id]) }}
          </template>
        </p>
        <p v-if="leaveAction === 'withdraw'" class="rounded-lg bg-rose-50 p-3 text-sm font-bold text-rose-950">
          取消後將收回 {{ pendingLeave.granted_points }} 點補課點數，並恢復你在原堂的座位。
        </p>
        <template v-else>
          <p class="text-sm">請假截止 {{ formatTime(pendingLeave.cutoff) }}</p>
          <p class="text-sm text-gray-600">請假生效後會釋出名額。截止前仍有空位且這筆點數可全數收回時，才可取消請假。</p>
        </template>
        <div class="flex flex-wrap justify-end gap-2">
          <button
            type="button"
            class="min-h-11 rounded-lg border border-gray-300 px-4"
            @click="closeLeaveDialog"
          >
            {{ leaveAction === 'withdraw' ? '保留請假' : '返回' }}
          </button>
          <button type="submit" class="min-h-11 rounded-lg bg-rose-800 px-4 font-medium text-white">
            {{ leaveAction === 'withdraw' ? '確認取消請假' : '確認請假' }}
          </button>
        </div>
      </form>
    </dialog>
  </section>
</template>
