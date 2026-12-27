<script setup lang="ts">
import StudentLeaveMakeupPanel from '@/components/StudentLeaveMakeupPanel.vue'
import SessionDoorCode from '@/components/SessionDoorCode.vue'
import { supabase } from '@/lib/supabaseClient'
import { computed, nextTick, onMounted, onUnmounted, ref } from 'vue'
import { useRoute, useRouter } from 'vue-router'
import {
  cancelMySingleSessionRegistration,
  cancelMyPendingRegistration,
  fetchMyRegistrations,
  submitPaymentReference,
} from '@/services/registrations'
import { fetchVenuePaymentSettings, type VenuePaymentSettings } from '@/services/paymentSettings'
import type { RegistrationWithClass } from '@/types/database'
import { fetchPublicClassSessions, type PublicClassSession } from '@/services/classSessions'
import { groupRowsByOrder } from '@/utils/orderGroups'

const route = useRoute()
const router = useRouter()

const registrations = ref<RegistrationWithClass[]>([])
const doorCodeVenueIds = ref<string[]>([])
const sessionsByClass = ref<Record<string, PublicClassSession[]>>({})
const leaveSessionIds = ref(new Set<string>())
const now = ref(Date.now())
let clock: ReturnType<typeof setInterval>
const taipeiDate = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Taipei', dateStyle: 'short' })
const taipeiDateTime = new Intl.DateTimeFormat('zh-TW', {
  timeZone: 'Asia/Taipei',
  dateStyle: 'medium',
  timeStyle: 'short',
  hourCycle: 'h23',
})
const taipeiTime = new Intl.DateTimeFormat('zh-TW', {
  timeZone: 'Asia/Taipei',
  timeStyle: 'short',
  hourCycle: 'h23',
})
const classTitle = (item: RegistrationWithClass) =>
  item.class_code ? `${item.class_code}｜${item.class_name}` : item.class_name
const classTitles = computed(() =>
  Object.fromEntries(registrations.value.map((item) => [item.class_id, classTitle(item)])),
)
const classIdsBySession = computed(() =>
  Object.fromEntries(
    Object.values(sessionsByClass.value).flat().map((session) => [session.id, session.class_id]),
  ),
)
const sessionEndTimes = computed(() =>
  Object.fromEntries(
    Object.values(sessionsByClass.value)
      .flat()
      .map((session) => [session.id, session.end_at]),
  ),
)
const paymentSettingsByVenue = ref<Record<string, VenuePaymentSettings | null>>({})
const loading = ref(true)
const errorMessage = ref('')
const pageActionMessage = ref('')
const showRegistrationSuccess = ref(route.query.registered === '1')
const registeredSession = typeof route.query.session === 'string' ? route.query.session : null
const registeredOrders = new Set([route.query.orders].flat().filter((id): id is string => typeof id === 'string'))

const paymentReferenceByOrder = ref<Record<string, string>>({})
const submittingOrderId = ref<string | null>(null)
const cancellingRegistrationId = ref<string | null>(null)
const successMessageByOrder = ref<Record<string, string>>({})
const paymentErrorByOrder = ref<Record<string, string>>({})

const orderGroups = computed(() => groupRowsByOrder(registrations.value))
const tabs = [
  { id: 'term', label: '期課報名' },
  { id: 'leave', label: '請假' },
  { id: 'makeup', label: '補課' },
  { id: 'single', label: '單堂報名' },
] as const
const selectedTab = ref<(typeof tabs)[number]['id']>(registeredSession ? 'single' : 'term')
const cards = computed(() =>
  orderGroups.value.flatMap((reg) =>
    reg.registrations
      .filter(
        (item) =>
          item.registration_type ===
          (selectedTab.value === 'single' ? 'single_session' : 'full_term'),
      )
      .map((item) => ({
        reg,
        item,
        showOrderPayment:
          item.id === (reg.registrations.find((row) => row.status === 'active') ?? reg).id,
      })),
  ),
)
const cardGroups = computed(() => {
  const groups = new Map<string, typeof cards.value>()
  for (const card of cards.value) {
    const key = selectedTab.value === 'term' ? card.item.class_id : card.item.id
    groups.set(key, [...(groups.get(key) ?? []), card])
  }
  return [...groups.entries()].map(([key, items]) => ({
    key,
    items: items.sort((a, b) => Number(b.item.status === 'active') - Number(a.item.status === 'active')),
  }))
})

function todayClassLabel(item: RegistrationWithClass) {
  if (item.status !== 'active') return ''

  const today = taipeiDate.format(now.value)
  const sessions = (sessionsByClass.value[item.class_id] ?? []).filter(
    (session) =>
      session.status === 'scheduled' && taipeiDate.format(new Date(session.start_at)) === today,
  )
  if (sessions.length === 0) return ''

  const onLeave = sessions.filter((session) => leaveSessionIds.value.has(session.id)).length
  if (onLeave === sessions.length) return '今日有課（已請假）'
  if (onLeave > 0) return '今日有課（部分堂次已請假）'
  return '今日有課'
}

const PAYMENT_STATUS_TEXT: Record<string, string> = {
  pending: '待付款',
  paid: '已付款',
}

function orderHasActive(reg: (typeof orderGroups.value)[number]) {
  return reg.registrations.some((item) => item.status === 'active')
}

function isCancelledSingleSession(reg: RegistrationWithClass) {
  return (
    reg.registration_type === 'single_session' &&
    (sessionsByClass.value[reg.class_id] ?? []).some(
      (session) => session.id === reg.class_session_id && session.status === 'cancelled',
    )
  )
}

const paymentOrder = computed(() => orderGroups.value.find((order) =>
  order.payment_status === 'pending' &&
  !order.payment_method &&
  !order.payment_reference &&
  !isCancelledSingleSession(order) &&
  orderHasActive(order) &&
  (!order.payment_due_at || Date.parse(order.payment_due_at) > now.value) &&
  !!paymentSettingsByVenue.value[order.venue_id] &&
  (registeredSession
    ? order.registrations.some((item) => item.class_session_id === registeredSession && item.status === 'active')
    : registeredOrders.has(order.order_id)),
))

async function goToPayment(method: 'bank-reference' | 'line-pay') {
  const order = paymentOrder.value
  if (!order) return
  selectedTab.value = registeredSession ? 'single' : 'term'
  await nextTick()
  const target = document.getElementById(`${method}-${order.order_id}`)
  if (!target) return
  const details = target.closest('details')
  if (details) details.open = true
  target.focus({ preventScroll: true })
  const section = method === 'line-pay' ? target.parentElement ?? target : target
  section.scrollIntoView({ block: 'center' })
}

function canSelfCancelOrder(reg: (typeof orderGroups.value)[number]) {
  if (reg.registration_type === 'single_session') {
    return (
      reg.payment_status === 'pending' &&
      reg.payment_method === 'line_pay_on_site' &&
      orderHasActive(reg)
    )
  }
  return (
    reg.payment_status === 'pending' &&
    !reg.payment_method &&
    !reg.payment_reference &&
    orderHasActive(reg)
  )
}

function formatCurrency(amount: number) {
  return new Intl.NumberFormat('zh-TW', {
    style: 'currency',
    currency: 'TWD',
    maximumFractionDigits: 0,
  }).format(amount)
}

function formatSessionDate(date: string) {
  const [year, month, day] = date.split('-').map(Number)
  const weekday = new Intl.DateTimeFormat('zh-TW', { weekday: 'short' }).format(
    new Date(year, month - 1, day),
  )

  return `${month}/${day}（${weekday}）`
}

function scheduledSessions(classId: string) {
  return (sessionsByClass.value[classId] ?? [])
    .filter((session) => session.status === 'scheduled' && Date.parse(session.start_at) >= now.value)
    .sort((a, b) => Date.parse(a.start_at) - Date.parse(b.start_at))
}

const termDoorSessions = computed(() => {
  const today = taipeiDate.format(now.value)
  const byClass: Partial<Record<string, PublicClassSession>> = {}
  for (const [classId, sessions] of Object.entries(sessionsByClass.value)) {
    byClass[classId] = sessions
      .filter(
        (session) =>
          session.status === 'scheduled' &&
          Date.parse(session.end_at) > now.value &&
          taipeiDate.format(new Date(session.start_at)) === today &&
          !leaveSessionIds.value.has(session.id),
      )
      .sort((a, b) => Date.parse(a.start_at) - Date.parse(b.start_at))[0]
  }
  return byClass
})

function cancelledSessions(classId: string) {
  return (sessionsByClass.value[classId] ?? []).filter((session) => session.status === 'cancelled')
}

function googleMapsUrl(address: string) {
  const baseUrl = ['https:', '//www.google.com', '/maps/search/'].join('')
  return `${baseUrl}?api=1&query=${encodeURIComponent(address)}`
}

function formatPaymentMethod(method: RegistrationWithClass['payment_method']) {
  if (method === 'bank_transfer') return '銀行轉帳'
  if (method === 'line_pay') return 'LINE Pay'
  if (method === 'line_pay_on_site') return '到場 LINE Pay'
  if (method === 'cash_on_site') return '現場付款'
  return ''
}

async function loadData() {
  loading.value = true
  errorMessage.value = ''

  try {
    const rows = await fetchMyRegistrations()
    registrations.value = rows

    const classIds = [...new Set(rows.map((row) => row.class_id).filter(Boolean))]
    const sessions = await fetchPublicClassSessions(classIds)

    sessionsByClass.value = sessions.reduce<Record<string, PublicClassSession[]>>(
      (groups, session) => {
        if (!groups[session.class_id]) {
          groups[session.class_id] = []
        }

        groups[session.class_id].push(session)
        return groups
      },
      {},
    )

    const venueIds = [...new Set(rows.map((row) => row.venue_id).filter(Boolean))]

    const entries = await Promise.all(
      venueIds.map(async (venueId) => {
        try {
          const settings = await fetchVenuePaymentSettings(venueId)
          return [venueId, settings] as const
        } catch {
          return [venueId, null] as const
        }
      }),
    )

    paymentSettingsByVenue.value = Object.fromEntries(entries)

    for (const reg of rows) {
      if (reg.payment_reference) {
        paymentReferenceByOrder.value[reg.order_id] = reg.payment_reference
      }
    }
  } catch (err) {
    errorMessage.value = err instanceof Error ? err.message : '報名紀錄載入失敗'
  } finally {
    loading.value = false
  }
}

async function submitBankTransfer(reg: RegistrationWithClass) {
  const reference = (paymentReferenceByOrder.value[reg.order_id] ?? '').trim()

  successMessageByOrder.value[reg.order_id] = ''
  paymentErrorByOrder.value[reg.order_id] = ''

  if (!/^\d{5}$/.test(reference)) {
    paymentErrorByOrder.value[reg.order_id] = '請輸入匯款帳號末五碼。'
    return
  }

  submittingOrderId.value = reg.order_id

  try {
    await submitPaymentReference(reg.order_id, 'bank_transfer', reference)
    successMessageByOrder.value[reg.order_id] = '付款資料已提交，待老師確認收款。'
    await loadData()
  } catch (err) {
    paymentErrorByOrder.value[reg.order_id] =
      err instanceof Error ? err.message : '付款資料提交失敗'
  } finally {
    submittingOrderId.value = null
  }
}

async function submitLinePay(reg: RegistrationWithClass) {
  successMessageByOrder.value[reg.order_id] = ''
  paymentErrorByOrder.value[reg.order_id] = ''
  submittingOrderId.value = reg.order_id

  try {
    await submitPaymentReference(reg.order_id, 'line_pay', null)
    successMessageByOrder.value[reg.order_id] = '已登記 LINE Pay，待老師確認收款。'
    await loadData()
  } catch (err) {
    paymentErrorByOrder.value[reg.order_id] =
      err instanceof Error ? err.message : '付款資料提交失敗'
  } finally {
    submittingOrderId.value = null
  }
}

async function cancelRegistration(reg: RegistrationWithClass) {
  const confirmed = window.confirm(
    `確定要取消「${reg.class_name}」嗎？\n\n取消後名額會立即釋出，訂單金額與多堂優惠也會依剩餘課程重新計算。`,
  )

  if (!confirmed) return

  cancellingRegistrationId.value = reg.id
  pageActionMessage.value = ''
  errorMessage.value = ''

  try {
    if (reg.registration_type === 'single_session') {
      await cancelMySingleSessionRegistration(reg.id)
    } else {
      await cancelMyPendingRegistration(reg.id)
    }
    pageActionMessage.value = `已取消「${reg.class_name}」，名額與應付金額已更新。`
    await loadData()
  } catch (err) {
    errorMessage.value = err instanceof Error ? err.message : '取消報名失敗'
  } finally {
    cancellingRegistrationId.value = null
  }
}

async function loadDoorCodeVenues() {
  try {
    const { data } = await supabase.from('venues').select('id').eq('door_codes_enabled', true)
    doorCodeVenueIds.value = (data ?? []).map((venue) => venue.id)
  } catch {
    doorCodeVenueIds.value = []
  }
}

onMounted(async () => {
  clock = setInterval(() => { now.value = Date.now() }, 1000)
  void loadDoorCodeVenues()
  if (showRegistrationSuccess.value) {
    const query = { ...route.query }
    delete query.registered
    delete query.orders
    delete query.session
    await router.replace({ query })
  }

  await loadData()
})
onUnmounted(() => clearInterval(clock))
</script>

<template>
  <section class="mx-auto max-w-2xl">
    <h1 class="text-xl font-bold text-gray-900">我的報名</h1>

    <nav aria-label="報名分類" class="mt-4 grid grid-cols-4 gap-1 rounded-xl bg-gray-100 p-1">
      <button
        v-for="tab in tabs"
        :key="tab.id"
        type="button"
        :aria-pressed="selectedTab === tab.id"
        class="min-h-11 rounded-lg px-1 text-sm font-medium"
        :class="selectedTab === tab.id ? 'bg-white text-pink-800 shadow-sm' : 'text-gray-600'"
        @click="selectedTab = tab.id"
      >
        {{ tab.label }}
      </button>
    </nav>

    <div
      v-if="showRegistrationSuccess && selectedTab === (registeredSession ? 'single' : 'term')"
      class="mt-4 rounded border border-green-300 bg-green-50 p-4 text-green-800"
    >
      <p class="font-semibold">✅ 報名成功！名額已為你保留。</p>
      <p class="mt-1 text-sm">請確認報名內容並完成付款。</p>
      <div v-if="paymentOrder" class="mt-3 space-y-2">
        <div class="flex flex-wrap items-center gap-3">
          <button
            type="button"
            class="min-h-11 rounded-lg bg-green-800 px-4 py-2 text-sm font-semibold text-white hover:bg-green-900"
            @click="goToPayment('bank-reference')"
          >
            前往回報匯款
          </button>
          <p class="text-sm font-medium">匯款後請填末五碼並送出</p>
        </div>
        <div class="flex flex-wrap items-center gap-3">
          <button
            type="button"
            class="min-h-11 rounded-lg border border-green-800 px-4 py-2 text-sm font-semibold hover:bg-green-100"
            @click="goToPayment('line-pay')"
          >
            前往 LINE Pay 付款說明
          </button>
          <p class="text-sm font-medium">請依說明付款並登記</p>
        </div>
      </div>
    </div>

    <p v-if="loading" class="mt-4 text-sm text-gray-500">載入中...</p>
    <p v-if="errorMessage" class="mt-4 text-sm text-red-600">{{ errorMessage }}</p>
    <p v-if="pageActionMessage" class="mt-4 text-sm text-green-700">
      {{ pageActionMessage }}
    </p>

    <StudentLeaveMakeupPanel
      :mode="selectedTab === 'leave' || selectedTab === 'makeup' ? selectedTab : null"
      :door-code-venue-ids="doorCodeVenueIds"
      :session-end-times="sessionEndTimes"
      :class-titles="classTitles"
      :class-ids-by-session="classIdsBySession"
      @leave-sessions="leaveSessionIds = new Set($event)"
    />

    <template v-if="selectedTab === 'term' || selectedTab === 'single'">
      <p v-if="!loading && cards.length === 0 && !errorMessage" class="mt-4 text-sm text-gray-500">
        目前還沒有任何報名紀錄。
        <RouterLink to="/courses" class="underline">去瀏覽課程</RouterLink>
      </p>

      <ul v-if="cards.length > 0" class="mt-4 space-y-4">
        <li
          v-for="group in cardGroups"
          :key="group.key"
          class="rounded border border-gray-200 bg-white p-4"
        >
          <component :is="selectedTab === 'term' ? 'details' : 'div'">
            <summary v-if="selectedTab === 'term'" class="cursor-pointer py-2 font-medium">
              {{ classTitle(group.items[0].item) }}
              <span v-if="todayClassLabel(group.items[0].item)" class="ml-2 text-sm font-bold text-rose-800">
                {{ todayClassLabel(group.items[0].item) }}
              </span>
            </summary>
            <div
              v-for="({ reg, item, showOrderPayment }, index) in group.items"
              :key="item.id"
              :class="{ 'mt-3 border-t border-gray-200 pt-3': index > 0 }"
            >
          <div class="font-medium text-gray-900">
            <div class="flex items-center justify-between gap-3">
              <span
                v-if="selectedTab === 'single' || index > 0 || item.status === 'cancelled'"
                class="min-w-0"
                :class="item.status === 'cancelled' ? 'text-gray-400 line-through' : ''"
              >
                {{ classTitle(item) }}
                <span v-if="item.status === 'cancelled'" class="text-xs no-underline">
                  （已取消）
                </span>
              </span>

              <button
                v-if="
                  item.status === 'active' &&
                  !isCancelledSingleSession(item) &&
                  canSelfCancelOrder(reg)
                "
                type="button"
                class="shrink-0 rounded border border-red-300 px-3 py-1 text-xs font-medium text-red-700 disabled:opacity-50"
                :disabled="cancellingRegistrationId === item.id"
                @click="cancelRegistration(item)"
              >
                {{ cancellingRegistrationId === item.id ? '取消中...' : '取消報名' }}
              </button>
            </div>

            <p
              v-if="item.registration_type === 'single_session' && item.session_start_at"
              class="mt-2 text-sm text-gray-600"
            >
              {{
                new Date(item.session_start_at).toLocaleString('zh-TW', { timeZone: 'Asia/Taipei' })
              }}
            </p>
            <SessionDoorCode
              v-if="
                item.registration_type === 'single_session' &&
                item.class_session_id &&
                item.status === 'active' &&
                !isCancelledSingleSession(item) &&
                doorCodeVenueIds.includes(item.venue_id)
              "
              :session-id="item.class_session_id"
            />
            <div
              v-if="item.registration_type === 'full_term' && index === 0"
              class="mt-2 text-xs font-normal leading-5"
            >
              <ul v-if="scheduledSessions(item.class_id).length" class="space-y-1 text-gray-600">
                <li
                  v-for="session in scheduledSessions(item.class_id)"
                  :key="session.id"
                >
                  <template v-if="session.original_session_date && session.original_session_date !== session.session_date">
                    {{ formatSessionDate(session.original_session_date) }} →
                  </template>
                  {{ taipeiDateTime.format(new Date(session.start_at)) }}–{{ taipeiTime.format(new Date(session.end_at)) }}
                </li>
              </ul>
              <SessionDoorCode
                v-if="
                  item.status === 'active' &&
                  doorCodeVenueIds.includes(item.venue_id) &&
                  termDoorSessions[item.class_id]
                "
                :session-id="termDoorSessions[item.class_id]!.id"
                :before-window="now < Date.parse(termDoorSessions[item.class_id]!.start_at) - 2 * 60 * 60 * 1000"
              />

              <p v-if="cancelledSessions(item.class_id).length > 0" class="mt-1 text-red-600">
                {{
                  cancelledSessions(item.class_id)
                    .map((session) => `${formatSessionDate(session.session_date)} ${session.postponement_pending ? '停課・順延日期待定' : '停課'}`)
                    .join('、')
                }}
              </p>

              <p v-if="(sessionsByClass[item.class_id] ?? []).length === 0" class="text-gray-400">
                上課日期尚未公布
              </p>
            </div>
          </div>

          <p class="mt-2 text-sm text-gray-500">{{ reg.venue_name }} ・ {{ reg.term_name }}</p>

          <a
            v-if="reg.venue_address"
            :href="googleMapsUrl(reg.venue_address)"
            target="_blank"
            rel="noopener noreferrer"
            class="mt-1 inline-flex items-start gap-1 text-sm text-pink-700 transition hover:text-pink-800 hover:underline"
            :aria-label="`在 Google 地圖查看 ${reg.venue_name} 地址`"
          >
            <span aria-hidden="true">📍</span>
            <span>{{ reg.venue_address }}</span>
          </a>

          <p class="text-sm text-gray-500">
            報名時間：{{ new Date(reg.created_at).toLocaleString('zh-TW') }}
          </p>

          <p
            class="text-sm"
            :class="
              item.status === 'active' && !isCancelledSingleSession(item)
                ? 'text-green-700'
                : 'text-gray-500'
            "
          >
            報名狀態：{{
              isCancelledSingleSession(item) ? '停課' : item.status === 'active' ? '有效' : '已取消'
            }}
          </p>

          <p
            class="mt-1 text-sm font-medium"
            :class="reg.payment_status === 'paid' ? 'text-green-700' : 'text-amber-600'"
          >
            {{ item.registration_type === 'full_term' ? '訂單付款狀態' : '付款狀態' }}：{{
              !isCancelledSingleSession(item) &&
              item.status === 'active' &&
              reg.on_site_payment_label
                ? reg.on_site_payment_label
                : (PAYMENT_STATUS_TEXT[reg.payment_status] ?? reg.payment_status)
            }}
          </p>

          <template v-if="showOrderPayment">
            <p class="mt-1 text-sm font-semibold text-gray-900">
              {{ reg.registrations.length > 1 ? '合併訂單金額' : '訂單金額' }}：{{
                formatCurrency(reg.total_amount)
              }}
            </p>
            <p v-if="reg.registrations.length > 1" class="mt-1 text-xs text-gray-500">
              同一筆訂單：{{ reg.class_names.join('、') }}
            </p>

            <div
              v-if="isCancelledSingleSession(reg)"
              class="mt-3 rounded bg-gray-50 p-3 text-sm text-gray-700"
            >
              此單堂已停課。{{
                reg.payment_status === 'paid'
                  ? '原收款紀錄已保留，退款請聯絡教室。'
                  : '無需到場付款。'
              }}
            </div>

            <div
              v-else-if="reg.payment_status === 'paid'"
              class="mt-3 rounded bg-green-50 p-3 text-sm text-green-800"
            >
              已確認收款
              <span v-if="reg.payment_method">
                ・{{ formatPaymentMethod(reg.payment_method) }}
              </span>
            </div>

            <div
              v-else-if="!orderHasActive(reg)"
              class="mt-3 rounded bg-gray-50 p-3 text-sm text-gray-600"
            >
              此筆訂單已取消，無需付款。
            </div>

            <div
              v-else-if="reg.payment_method === 'line_pay_on_site'"
              class="mt-3 rounded border border-pink-200 bg-pink-50 p-4 text-sm text-pink-900"
            >
              <p class="font-bold">{{ reg.on_site_payment_label ?? '現場待付款' }}</p>
              <p class="mt-1">請於上課現場使用 LINE Pay；實收後由管理員確認。</p>
            </div>

            <div v-else class="mt-4 rounded border border-amber-200 bg-amber-50 p-4">
              <template v-if="paymentSettingsByVenue[reg.venue_id]">
                <p class="font-semibold text-gray-900">付款方式</p>
                <p v-if="reg.payment_due_at && !reg.payment_method" class="mt-2 text-sm font-medium text-amber-900">
                  請於 {{ new Date(reg.payment_due_at).toLocaleString('zh-TW', { timeZone: 'Asia/Taipei', hour12: false }) }}（台北時間）前完成付款並回報。{{ item.registration_type === 'single_session' ? '逾期未回報將釋出名額。' : '逾期後請聯絡老師。' }}
                </p>

                <p
                  v-if="reg.payment_method || reg.payment_reference"
                  class="mt-2 rounded bg-amber-100 p-2 text-xs text-amber-800"
                >
                  你已提交付款資訊；如需取消報名，請聯絡老師協助處理。
                </p>

                <div class="mt-3">
                  <p class="font-medium text-gray-900">銀行轉帳</p>

                  <p class="mt-1 text-sm text-gray-700">
                    {{ paymentSettingsByVenue[reg.venue_id]?.bank_name }}
                    <span v-if="paymentSettingsByVenue[reg.venue_id]?.bank_code">
                      （{{ paymentSettingsByVenue[reg.venue_id]?.bank_code }}）
                    </span>
                  </p>

                  <p class="text-sm text-gray-700">
                    帳號：{{ paymentSettingsByVenue[reg.venue_id]?.bank_account }}
                  </p>

                  <label :for="`bank-reference-${reg.order_id}`" class="mt-3 block text-sm font-medium text-gray-700">
                    匯款帳號末五碼
                  </label>

                  <div class="mt-1 flex gap-2">
                    <input
                      :id="`bank-reference-${reg.order_id}`"
                      v-model="paymentReferenceByOrder[reg.order_id]"
                      inputmode="numeric"
                      maxlength="5"
                      placeholder="例如：12345"
                      class="min-w-0 flex-1 rounded border border-gray-300 px-3 py-2 text-sm"
                    />

                    <button
                      type="button"
                      class="rounded bg-gray-900 px-4 py-2 text-sm font-medium text-white disabled:opacity-50"
                      :disabled="submittingOrderId === reg.order_id"
                      @click="submitBankTransfer(reg)"
                    >
                      提交
                    </button>
                  </div>

                  <p
                    v-if="reg.payment_method === 'bank_transfer' && reg.payment_reference"
                    class="mt-2 text-xs text-amber-700"
                  >
                    已提交末五碼 {{ reg.payment_reference }}，待老師確認。
                  </p>
                </div>

                <div class="mt-5 border-t border-amber-200 pt-4">
                  <p class="font-medium text-gray-900">LINE Pay</p>

                  <p class="mt-1 text-sm text-gray-700">
                    {{ paymentSettingsByVenue[reg.venue_id]?.line_pay_instructions }}
                  </p>

                  <button
                    type="button"
                    class="mt-3 rounded border border-gray-900 px-4 py-2 text-sm font-medium text-gray-900 disabled:opacity-50"
                    :disabled="submittingOrderId === reg.order_id"
                    :id="`line-pay-${reg.order_id}`"
                    @click="submitLinePay(reg)"
                  >
                    登記使用 LINE Pay
                  </button>

                  <p v-if="reg.payment_method === 'line_pay'" class="mt-2 text-xs text-amber-700">
                    已登記 LINE Pay，待老師確認收款。
                  </p>
                </div>

                <p v-if="successMessageByOrder[reg.order_id]" class="mt-3 text-sm text-green-700">
                  {{ successMessageByOrder[reg.order_id] }}
                </p>

                <p v-if="paymentErrorByOrder[reg.order_id]" class="mt-3 text-sm text-red-600">
                  {{ paymentErrorByOrder[reg.order_id] }}
                </p>
              </template>

              <p v-else class="text-sm text-red-600">付款資訊尚未設定，請聯絡老師。</p>
            </div>
          </template>
            </div>
          </component>
        </li>
      </ul>
    </template>
  </section>
</template>

