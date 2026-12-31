<script setup lang="ts">
import AdminMakeupCopays from '@/components/AdminMakeupCopays.vue'
import { computed, onMounted, ref } from 'vue'
import {
  adminCancelPendingRegistration,
  adminCancelPaidTermRegistration,
  adminConfirmSingleSessionNoShow,
  adminConvertPaidSingleToTerm,
  adminMarkOrderPaid,
  fetchAllRegistrationsForAdmin,
} from '@/services/registrations'
import { fetchAdminClasses } from '@/services/adminClasses'
import { studentDisplayName } from '@/utils/studentNames'
import { groupRowsByOrder } from '@/utils/orderGroups'

type AdminRegistrationRow = Awaited<ReturnType<typeof fetchAllRegistrationsForAdmin>>[number]
type AdminOrderGroup = AdminRegistrationRow & {
  class_names: string[]
  registrations: AdminRegistrationRow[]
}

const registrations = ref<AdminRegistrationRow[]>([])
const classes = ref<Awaited<ReturnType<typeof fetchAdminClasses>>>([])
const loading = ref(true)
const errorMessage = ref('')
const classFilter = ref('')
const searchText = ref('')
const confirmingOrderId = ref<string | null>(null)
const cancellingRegistrationId = ref<string | null>(null)
const paidCancelDialog = ref<HTMLDialogElement | null>(null)
const paidCancelTarget = ref<AdminRegistrationRow | null>(null)
const paidCancelReason = ref('')
const paidCancelError = ref('')
const noShowRegistrationId = ref<string | null>(null)
const actionMessage = ref('')

const conversionDialog = ref<HTMLDialogElement | null>(null)
const conversionTarget = ref<AdminRegistrationRow | null>(null)
const conversionReceived = ref(false)
const conversionBusy = ref(false)
const conversionError = ref('')
const conversionPrice = computed(() =>
  classes.value.find((item) => item.id === conversionTarget.value?.class_id)?.full_term_price ?? null,
)
const conversionBalance = computed(() => {
  if (!conversionTarget.value || conversionPrice.value === null) return null
  return Math.round((conversionPrice.value - conversionTarget.value.total_amount) * 100) / 100
})

function openConversion(reg: AdminRegistrationRow) {
  conversionTarget.value = reg
  conversionReceived.value = false
  conversionError.value = ''
  conversionDialog.value?.showModal()
}

async function confirmConversion() {
  const target = conversionTarget.value
  const balance = conversionBalance.value
  if (!target || balance === null || balance < 0 || conversionBusy.value) return
  conversionBusy.value = true
  conversionError.value = ''
  try {
    await adminConvertPaidSingleToTerm(target.id, balance, conversionReceived.value)
    conversionDialog.value?.close()
    actionMessage.value = '已轉入期課。'
    await loadRegistrations()
  } catch (error) {
    conversionError.value = error instanceof Error ? error.message : '轉入期課失敗。'
  } finally {
    conversionBusy.value = false
  }
}

const PAYMENT_STATUS_TEXT: Record<string, string> = {
  pending: '待付款',
  paid: '已付款',
}

const classOptions = computed(() =>
  classes.value
    .filter((c) => c.is_active)
    .map((c) => ({
      id: c.id,
      value: c.id,
      label: c.class_code ? c.class_code + '｜' + c.name : c.name,
    }))
    .sort((a, b) => a.label.localeCompare(b.label, 'zh-TW')),
)

const orderGroups = computed(() => groupRowsByOrder(registrations.value))

const showCancelled = ref(false)
const paymentFilter = ref<'all' | 'unpaid' | 'paid'>('all')

const matchingRegistrations = computed(() => {
  return orderGroups.value.filter((r) => {
    if (paymentFilter.value === 'unpaid' && !canCollectPayment(r)) return false
    if (paymentFilter.value === 'paid' && r.payment_status !== 'paid') return false
    if (classFilter.value && !r.registrations.some((item) => item.class_id === classFilter.value)) return false

    if (searchText.value) {
      const needle = searchText.value.trim()
      const haystack =
        `${r.student_name ?? ''} ${r.student_line_display_name ?? ''} ${r.student_phone ?? ''} ${r.payment_reference ?? ''}`

      if (!haystack.includes(needle)) return false
    }

    return true
  })
})

const cancelledCount = computed(() => matchingRegistrations.value.filter((reg) => !orderHasActive(reg)).length)
const filteredRegistrations = computed(() => showCancelled.value
  ? matchingRegistrations.value
  : matchingRegistrations.value.filter(orderHasActive))

function orderHasActive(reg: AdminOrderGroup) {
  return reg.registrations.some((item) => item.status === 'active')
}

function isStoppedSingle(reg: AdminRegistrationRow) {
  return reg.registration_type === 'single_session' && reg.session_status === 'cancelled'
}

function canCollectPayment(reg: AdminOrderGroup) {
  return reg.payment_status === 'pending' && orderHasActive(reg) &&
    !reg.registrations.some(isStoppedSingle)
}

function showPaymentDeadline(reg: AdminOrderGroup) {
  return canCollectPayment(reg) && reg.payment_method !== 'line_pay_on_site' && Boolean(reg.payment_due_at)
}

function paymentStatusLabel(reg: AdminOrderGroup) {
  if (reg.payment_status === 'pending' && !canCollectPayment(reg)) return registrationStatusLabel(reg)
  if (reg.payment_status === 'pending' && reg.payment_method === 'line_pay_on_site' &&
      canCollectPayment(reg)) return '現場待付款'
  return PAYMENT_STATUS_TEXT[reg.payment_status] ?? reg.payment_status
}

function registrationStatusLabel(reg: AdminOrderGroup) {
  if (reg.registrations.some((item) => item.cancelled_reason === 'converted_to_full_term')) return '已轉期課'
  if (reg.registrations.some(isStoppedSingle)) return '停課'
  return orderHasActive(reg) ? '有效' : '已取消'
}

function formatCurrency(amount: number) {
  return new Intl.NumberFormat('zh-TW', {
    style: 'currency',
    currency: 'TWD',
    maximumFractionDigits: 0,
  }).format(amount)
}

function formatPaymentMethod(method: AdminRegistrationRow['payment_method']) {
  if (method === 'bank_transfer') return '銀行轉帳'
  if (method === 'line_pay') return 'LINE Pay'
  if (method === 'line_pay_on_site') return '到場 LINE Pay'
  if (method === 'cash_on_site') return '現場付款'
  return '尚未提交'
}

function formatDateTime(value: string | Date) {
  return new Intl.DateTimeFormat('zh-TW', {
    timeZone: 'Asia/Taipei',
    month: 'numeric',
    day: 'numeric',
    hour: '2-digit',
    minute: '2-digit',
    hourCycle: 'h23',
  }).format(new Date(value))
}

function paymentTimeStatus(reg: AdminOrderGroup) {
  if (!showPaymentDeadline(reg) || !reg.payment_due_at) return ''

  const differenceMs = Date.parse(reg.payment_due_at) - Date.now()
  const differenceMinutes = Math.ceil(Math.abs(differenceMs) / (60 * 1000))

  if (differenceMinutes < 60) {
    return differenceMs > 0
      ? '剩餘 ' + differenceMinutes + ' 分鐘'
      : '已逾期 ' + differenceMinutes + ' 分鐘'
  }

  const differenceHours = Math.ceil(differenceMinutes / 60)
  return differenceMs > 0
    ? '剩餘約 ' + differenceHours + ' 小時'
    : '已逾期約 ' + differenceHours + ' 小時'
}

function isPaymentOverdue(reg: AdminOrderGroup) {
  return (
    showPaymentDeadline(reg) &&
    reg.payment_due_at != null &&
    Date.parse(reg.payment_due_at) <= Date.now()
  )
}

async function loadRegistrations() {
  loading.value = true
  errorMessage.value = ''

  try {
    const [registrationRows, classRows] = await Promise.all([
      fetchAllRegistrationsForAdmin(),
      fetchAdminClasses(),
    ])
    registrations.value = registrationRows
    classes.value = classRows
  } catch (err) {
    errorMessage.value = err instanceof Error ? err.message : '報名資料載入失敗'
  } finally {
    loading.value = false
  }
}

async function confirmPayment(reg: AdminRegistrationRow) {
  const confirmed = window.confirm(
    `確認已收到 ${reg.student_name ?? reg.student_phone ?? '此學生'} 的款項 ${formatCurrency(reg.total_amount)} 嗎？`,
  )

  if (!confirmed) return

  confirmingOrderId.value = reg.order_id
  actionMessage.value = ''
  errorMessage.value = ''

  try {
    await adminMarkOrderPaid(reg.order_id)
    actionMessage.value = '已確認收款。'
    await loadRegistrations()
  } catch (err) {
    errorMessage.value = err instanceof Error ? err.message : '確認收款失敗'
  } finally {
    confirmingOrderId.value = null
  }
}

async function cancelRegistration(reg: AdminRegistrationRow) {
  if (reg.payment_status === 'paid') {
    paidCancelTarget.value = reg
    paidCancelReason.value = ''
    paidCancelError.value = ''
    paidCancelDialog.value?.showModal()
    return
  }
  const confirmed = window.confirm(
    `確定要替 ${reg.student_name ?? reg.student_phone ?? '此學生'} 取消「${reg.class_name}」嗎？\n\n名額會立即釋出，訂單金額及多堂優惠會依剩餘課程重新計算。`,
  )
  if (!confirmed) return

  cancellingRegistrationId.value = reg.id
  actionMessage.value = ''
  errorMessage.value = ''

  try {
    await adminCancelPendingRegistration(reg.id)
    actionMessage.value = `已取消「${reg.class_name}」，名額與訂單金額已更新。`
    await loadRegistrations()
  } catch (err) {
    errorMessage.value = err instanceof Error ? err.message : '取消報名失敗'
  } finally {
    cancellingRegistrationId.value = null
  }
}

async function confirmNoShow(reg: AdminRegistrationRow) {
  if (!window.confirm(`確認 ${reg.student_name ?? reg.student_phone ?? '此學生'} 未到嗎？同一筆只會計一次。`)) return
  noShowRegistrationId.value = reg.id
  actionMessage.value = ''
  errorMessage.value = ''
  try {
    const count = await adminConfirmSingleSessionNoShow(reg.id)
    actionMessage.value = `已記錄未到；此學員累計 ${count} 次。`
    await loadRegistrations()
  } catch (err) {
    errorMessage.value = err instanceof Error ? err.message : '未到確認失敗'
  } finally {
    noShowRegistrationId.value = null
  }
}

async function confirmPaidCancellation() {
  const target = paidCancelTarget.value
  const reason = paidCancelReason.value.trim()
  if (!target || !reason || cancellingRegistrationId.value) return
  cancellingRegistrationId.value = target.id
  paidCancelError.value = ''
  actionMessage.value = ''
  try {
    await adminCancelPaidTermRegistration(target.id, reason)
    paidCancelDialog.value?.close()
    actionMessage.value = `已取消「${target.class_name}」並釋出名額，原收款保留。`
    await loadRegistrations()
  } catch (err) {
    paidCancelError.value = err instanceof Error ? err.message : '取消報名失敗'
  } finally {
    cancellingRegistrationId.value = null
  }
}

onMounted(loadRegistrations)
</script>

<template>
  <section class="mx-auto max-w-6xl">
    <h1 class="text-xl font-bold text-gray-900">報名與付款管理</h1>
    <AdminMakeupCopays />

    <p v-if="loading" class="mt-4 text-sm text-gray-500">載入中...</p>
    <p v-if="errorMessage" class="mt-4 text-sm text-red-600">{{ errorMessage }}</p>
    <p v-if="actionMessage" class="mt-4 text-sm text-green-700">{{ actionMessage }}</p>

    <div v-if="!loading && !errorMessage" class="mt-4 flex flex-wrap gap-3">
      <select
        v-model="classFilter"
        class="rounded border border-gray-300 px-3 py-2 text-sm"
      >
        <option value="">全部班級</option>
        <option v-for="option in classOptions" :key="option.id" :value="option.value">
          {{ option.label }}
        </option>
      </select>

      <select v-model="paymentFilter" aria-label="付款狀態" class="rounded border border-gray-300 px-3 py-2 text-sm">
        <option value="all">全部付款狀態</option>
        <option value="unpaid">未付款</option>
        <option value="paid">已付款</option>
      </select>

      <input
        v-model="searchText"
        type="text"
        placeholder="搜尋中文本名、LINE 顯示名字、手機或末五碼"
        class="rounded border border-gray-300 px-3 py-2 text-sm"
      />
      <button
        v-if="cancelledCount"
        type="button"
        class="rounded border border-gray-300 px-3 py-2 text-sm"
        :aria-pressed="showCancelled"
        @click="showCancelled = !showCancelled"
      >
        {{ showCancelled ? '隱藏已取消報名' : `顯示已取消報名（${cancelledCount}）` }}
      </button>
    </div>

    <div v-if="!loading && !errorMessage" class="mt-4">
      <div class="space-y-4 sm:hidden">
        <article
          v-for="reg in filteredRegistrations"
          :key="`mobile-${reg.order_id}`"
          class="rounded-2xl border border-gray-200 bg-white p-4 shadow-sm"
        >
          <div class="flex items-start justify-between gap-3">
            <div class="min-w-0">
              <p class="font-bold text-gray-900">
                {{ studentDisplayName(reg.student_name, reg.student_line_display_name) }}
              </p>
              <p class="mt-1 text-sm text-gray-500">{{ reg.student_phone }}</p>
            </div>

            <span
              class="shrink-0 rounded-full px-3 py-1 text-xs font-bold"
              :class="
                reg.payment_status === 'paid'
                  ? 'bg-green-50 text-green-700'
                  : canCollectPayment(reg) ? 'bg-amber-50 text-amber-700' : 'bg-gray-100 text-gray-600'
              "
            >
              {{ paymentStatusLabel(reg) }}
            </span>
          </div>

          <div class="mt-4 rounded-xl bg-gray-50 p-3">
            <p class="text-xs font-medium text-gray-400">報名班級</p>
            <ul class="mt-2 space-y-3">
              <li
                v-for="item in reg.registrations"
                :key="item.id"
                class="flex items-center justify-between gap-3"
              >
                <span
                  class="text-sm font-medium text-gray-900"
                  :class="item.status === 'cancelled' ? 'text-gray-400 line-through' : ''"
                >
                  {{ item.class_code ? `${item.class_code}｜` : '' }}{{ item.class_name }}
                  <span v-if="item.status === 'cancelled'" class="text-xs">（已取消）</span>
                </span>

                <button
                  v-if="item.status === 'active' && ((reg.payment_status === 'pending' && item.registration_type !== 'single_session') || (reg.payment_status === 'paid' && item.registration_type === 'full_term'))"
                  type="button"
                  class="shrink-0 rounded-lg border border-red-300 px-3 py-2 text-xs font-medium text-red-700 disabled:opacity-50"
                  :disabled="cancellingRegistrationId === item.id"
                  @click="cancelRegistration(item)"
                >
                  {{ cancellingRegistrationId === item.id ? '取消中...' : '取消' }}
                </button>
                <button
                  v-if="reg.payment_status === 'paid' && item.status === 'active' && item.registration_type === 'single_session' && !isStoppedSingle(item)"
                  type="button"
                  class="shrink-0 rounded border border-rose-300 px-2 py-2 text-xs font-medium text-rose-800"
                  @click="openConversion(item)"
                >轉期課</button>
                <button
                  v-if="item.status === 'active' && item.registration_type === 'single_session' && !isStoppedSingle(item)"
                  type="button"
                  class="shrink-0 rounded-lg border border-amber-400 px-3 py-2 text-xs font-medium text-amber-800 disabled:opacity-50"
                  :disabled="noShowRegistrationId === item.id"
                  @click="confirmNoShow(item)"
                >
                  {{ noShowRegistrationId === item.id ? '處理中...' : '確認未到' }}
                </button>
              </li>
            </ul>
          </div>

          <p class="mt-3 text-sm text-gray-600">
            {{ reg.venue_name }} ・ {{ reg.term_name }}
          </p>

          <div class="mt-3 border-t border-gray-100 pt-3 text-sm">
            <div class="flex justify-between gap-3">
              <span class="text-gray-500">報名時間</span>
              <span class="text-right text-gray-800">
                {{ formatDateTime(reg.order_created_at) }}
              </span>
            </div>

            <template v-if="showPaymentDeadline(reg) && reg.payment_due_at">
              <div class="mt-2 flex justify-between gap-3">
                <span class="text-gray-500">付款期限</span>
                <span class="text-right text-gray-800">
                  {{ formatDateTime(reg.payment_due_at) }}
                </span>
              </div>
              <p
                class="mt-2 text-right text-xs font-bold"
                :class="isPaymentOverdue(reg) ? 'text-red-700' : canCollectPayment(reg) ? 'text-amber-600' : 'text-gray-500'"
              >
                {{ paymentTimeStatus(reg) }}
              </p>
            </template>
          </div>

          <dl class="mt-3 grid grid-cols-2 gap-3 rounded-xl bg-pink-50/60 p-3 text-sm">
            <div>
              <dt class="text-xs text-gray-500">金額</dt>
              <dd class="mt-1 font-bold text-gray-900">{{ formatCurrency(reg.total_amount) }}</dd>
            </div>
            <div>
              <dt class="text-xs text-gray-500">付款方式</dt>
              <dd class="mt-1 text-gray-800">{{ formatPaymentMethod(reg.payment_method) }}</dd>
            </div>
            <div>
              <dt class="text-xs text-gray-500">末五碼</dt>
              <dd class="mt-1 font-mono text-gray-800">{{ reg.payment_reference ?? '—' }}</dd>
            </div>
            <div>
              <dt class="text-xs text-gray-500">報名狀態</dt>
              <dd class="mt-1 text-gray-800">{{ registrationStatusLabel(reg) }}</dd>
            </div>
          </dl>

          <button
            v-if="canCollectPayment(reg)"
            type="button"
            class="mt-4 min-h-11 w-full rounded-xl bg-green-700 px-4 py-2 text-sm font-bold text-white disabled:opacity-50"
            :disabled="confirmingOrderId === reg.order_id"
            @click="confirmPayment(reg)"
          >
            {{ confirmingOrderId === reg.order_id ? '處理中...' : '確認收款' }}
          </button>

          <p v-else-if="reg.payment_status === 'paid'" class="mt-4 text-center text-sm font-bold text-green-700">
            已確認收款
          </p>
          <p v-else class="mt-4 text-center text-sm text-gray-500">此訂單無需付款</p>
        </article>
      </div>

      <div class="hidden overflow-x-auto sm:block">
        <table class="min-w-full divide-y divide-gray-200 text-sm">
        <thead>
          <tr class="text-left text-gray-500">
            <th class="py-2 pr-4">學生</th>
            <th class="py-2 pr-4">手機</th>
            <th class="py-2 pr-4">班級</th>
            <th class="py-2 pr-4">場地／期別</th>
            <th class="py-2 pr-4">報名／付款期限</th>
            <th class="py-2 pr-4">金額</th>
            <th class="py-2 pr-4">付款方式</th>
            <th class="py-2 pr-4">末五碼</th>
            <th class="py-2 pr-4">付款狀態</th>
            <th class="py-2 pr-4">報名狀態</th>
            <th class="py-2 pr-4">操作</th>
          </tr>
        </thead>

        <tbody class="divide-y divide-gray-100">
          <tr v-for="reg in filteredRegistrations" :key="reg.order_id">
            <td class="py-3 pr-4 align-top">
              {{ studentDisplayName(reg.student_name, reg.student_line_display_name) }}
            </td>

            <td class="py-3 pr-4 align-top">
              {{ reg.student_phone }}
            </td>

            <td class="py-3 pr-4 align-top">
              <ul class="space-y-2">
                <li
                  v-for="item in reg.registrations"
                  :key="item.id"
                  class="flex min-w-[13rem] items-center justify-between gap-2"
                >
                  <span :class="item.status === 'cancelled' ? 'text-gray-400 line-through' : ''">
                    • {{ item.class_code ? `${item.class_code}｜` : '' }}{{ item.class_name }}
                    <span v-if="item.status === 'cancelled'" class="text-xs">（已取消）</span>
                  </span>
                  <button
                    v-if="item.status === 'active' && ((reg.payment_status === 'pending' && item.registration_type !== 'single_session') || (reg.payment_status === 'paid' && item.registration_type === 'full_term'))"
                    type="button"
                    class="shrink-0 rounded border border-red-300 px-2 py-1 text-xs font-medium text-red-700 disabled:opacity-50"
                    :disabled="cancellingRegistrationId === item.id"
                    @click="cancelRegistration(item)"
                  >
                    {{ cancellingRegistrationId === item.id ? '取消中...' : '取消' }}
                  </button>
                  <button
                    v-if="reg.payment_status === 'paid' && item.status === 'active' && item.registration_type === 'single_session' && !isStoppedSingle(item)"
                    type="button"
                    class="shrink-0 rounded border border-rose-300 px-2 py-2 text-xs font-medium text-rose-800"
                    @click="openConversion(item)"
                  >轉期課</button>
                  <button
                    v-if="item.status === 'active' && item.registration_type === 'single_session' && !isStoppedSingle(item)"
                    type="button"
                    class="shrink-0 rounded border border-amber-400 px-2 py-1 text-xs font-medium text-amber-800 disabled:opacity-50"
                    :disabled="noShowRegistrationId === item.id"
                    @click="confirmNoShow(item)"
                  >
                    {{ noShowRegistrationId === item.id ? '處理中...' : '未到' }}
                  </button>
                </li>
              </ul>
            </td>

            <td class="py-3 pr-4 align-top">
              {{ reg.venue_name }} ・ {{ reg.term_name }}
            </td>

            <td class="min-w-[10rem] py-3 pr-4 align-top text-xs">
              <div class="text-gray-700">
                {{ formatDateTime(reg.order_created_at) }} 報名
              </div>

              <template v-if="showPaymentDeadline(reg) && reg.payment_due_at">
                <div class="mt-1 text-gray-500">
                  {{ formatDateTime(reg.payment_due_at) }} 前付款
                </div>
                <div
                  class="mt-1 font-medium"
                  :class="isPaymentOverdue(reg) ? 'text-red-700' : canCollectPayment(reg) ? 'text-amber-600' : 'text-gray-500'"
                >
                  {{ paymentTimeStatus(reg) }}
                </div>
              </template>

              <div v-else-if="reg.payment_status === 'paid'" class="mt-1 text-green-700">
                已完成付款
              </div>

              <div v-else-if="!orderHasActive(reg)" class="mt-1 text-gray-500">訂單已取消</div>
            </td>

            <td class="py-3 pr-4 align-top font-medium">
              {{ formatCurrency(reg.total_amount) }}
            </td>

            <td class="py-3 pr-4 align-top">
              {{ formatPaymentMethod(reg.payment_method) }}
            </td>

            <td class="py-3 pr-4 align-top font-mono">
              {{ reg.payment_reference ?? '—' }}
            </td>

            <td class="py-3 pr-4 align-top">
              <span
                class="font-medium"
                :class="reg.payment_status === 'paid' ? 'text-green-700' : canCollectPayment(reg) ? 'text-amber-600' : 'text-gray-500'"
              >
                {{ paymentStatusLabel(reg) }}
              </span>
            </td>

            <td class="py-3 pr-4 align-top">
              {{ registrationStatusLabel(reg) }}
            </td>

            <td class="py-3 pr-4 align-top">
              <button
                v-if="canCollectPayment(reg)"
                type="button"
                class="rounded bg-green-700 px-3 py-2 text-xs font-medium text-white disabled:opacity-50"
                :disabled="confirmingOrderId === reg.order_id"
                @click="confirmPayment(reg)"
              >
                {{ confirmingOrderId === reg.order_id ? '處理中...' : '確認收款' }}
              </button>

              <span v-else-if="reg.payment_status === 'paid'" class="text-xs text-green-700">
                已確認
              </span>
              <span v-else class="text-xs text-gray-500">無需付款</span>
            </td>
          </tr>
        </tbody>
        </table>
      </div>

      <p
        v-if="filteredRegistrations.length === 0"
        class="mt-4 text-sm text-gray-500"
      >
        沒有符合篩選條件的報名紀錄。
      </p>
    </div>
    <dialog ref="paidCancelDialog" aria-labelledby="paid-cancel-title"
      class="m-auto w-[calc(100%-2rem)] max-w-md rounded-xl border bg-white p-5 shadow-xl backdrop:bg-black/40"
      @cancel="cancellingRegistrationId && $event.preventDefault()">
      <form v-if="paidCancelTarget" class="space-y-3" @submit.prevent="confirmPaidCancellation">
        <h2 id="paid-cancel-title" class="font-bold">取消已付款期課報名</h2>
        <p>學員 {{ paidCancelTarget.student_name || paidCancelTarget.student_phone || '姓名未設定' }}</p>
        <p>班級 {{ paidCancelTarget.class_code ? `${paidCancelTarget.class_code}｜` : '' }}{{ paidCancelTarget.class_name }}</p>
        <p class="text-sm text-gray-600">只取消此班並釋出名額。原收款和同訂單其他班級會保留。</p>
        <label class="block text-sm">取消原因
          <textarea v-model="paidCancelReason" required maxlength="200" class="mt-1 block w-full rounded border p-2" />
        </label>
        <p v-if="paidCancelError" role="alert" class="text-sm text-red-700">{{ paidCancelError }}</p>
        <div class="flex justify-end gap-2">
          <button type="button" class="min-h-11 rounded border px-3" :disabled="!!cancellingRegistrationId" @click="paidCancelDialog?.close()">返回</button>
          <button type="submit" class="min-h-11 rounded bg-red-800 px-3 text-white disabled:opacity-50"
            :disabled="!paidCancelReason.trim() || !!cancellingRegistrationId">確認取消</button>
        </div>
      </form>
    </dialog>
    <dialog ref="conversionDialog" aria-labelledby="term-conversion-title"
      class="m-auto w-[calc(100%-2rem)] max-w-md rounded-xl border bg-white p-5 shadow-xl backdrop:bg-black/40"
      @cancel="conversionBusy && $event.preventDefault()">
      <form v-if="conversionTarget" class="space-y-3" @submit.prevent="confirmConversion">
        <h2 id="term-conversion-title" class="font-bold">單堂轉期課</h2>
        <p>{{ conversionTarget.student_name || '姓名未設定' }}・{{ conversionTarget.class_code }} {{ conversionTarget.class_name }}</p>
        <p>期課費用 NT\$ {{ conversionPrice ?? '—' }}，折抵單堂已收 NT\$ {{ conversionTarget.total_amount }}</p>
        <template v-if="conversionBalance !== null && conversionBalance >= 0">
          <p>補款 NT\$ {{ conversionBalance }}</p>
          <label v-if="conversionBalance > 0" class="flex items-center gap-2">
            <input v-model="conversionReceived" type="checkbox" :disabled="conversionBusy" />
            補款已全額收到
          </label>
        </template>
        <p v-else role="alert">目前無法計算補款，請核對班級及原收款。</p>
        <p v-if="conversionError" role="alert" class="text-sm text-red-700">{{ conversionError }}</p>
        <div class="flex justify-end gap-2">
          <button type="button" class="min-h-11 rounded border px-3" :disabled="conversionBusy" @click="conversionDialog?.close()">返回</button>
          <button type="submit" class="min-h-11 rounded bg-rose-800 px-3 text-white disabled:opacity-50"
            :disabled="conversionBusy || conversionBalance === null || conversionBalance < 0">確認轉入</button>
        </div>
      </form>
    </dialog>
  </section>
</template>
