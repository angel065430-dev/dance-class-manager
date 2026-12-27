<script setup lang="ts">
import { onMounted, ref } from 'vue'
import {
  fetchAdminMakeupCopays, fetchAdminSessionRoster, recordAdminMakeupCopay,
  type AdminMakeupCopay, type AdminSessionRoster,
} from '@/services/adminClassSessions'

const props = defineProps<{ sessionId: string }>()
const emit = defineEmits<{ close: [] }>()
const dialog = ref<HTMLDialogElement | null>(null)
const roster = ref<AdminSessionRoster | null>(null)
const failed = ref(false)
const copays = ref<AdminMakeupCopay[]>([])
const copayFailed = ref(false)
const savingCopay = ref(false)
const copayLabels = {
  unpaid: '待收款',
  paid: '已收款',
  cancelled: '已取消，未登記收款',
  refund_due: '待退款',
  refunded: '已退款',
}

async function loadCopays() {
  copayFailed.value = false
  try {
    copays.value = await fetchAdminMakeupCopays(props.sessionId)
  } catch {
    copayFailed.value = true
  }
}

async function recordCopay(copay: AdminMakeupCopay, action: 'receive' | 'refund') {
  const label = action === 'receive' ? '收到' : '退還'
  if (savingCopay.value || !window.confirm(`確認已${label} ${copay.name} 的 NT$150？`)) return
  savingCopay.value = true
  try {
    await recordAdminMakeupCopay(copay.id, action)
    await loadCopays()
  } catch {
    copayFailed.value = true
  } finally {
    savingCopay.value = false
  }
}
const groups = [
  { key: 'term_attendees', label: '期課出席' },
  { key: 'leaves', label: '請假' },
  { key: 'makeup', label: '補課' },
  { key: 'single', label: '單堂' },
] as const
const taipeiTime = new Intl.DateTimeFormat('zh-TW', {
  timeZone: 'Asia/Taipei',
  timeStyle: 'short',
  hourCycle: 'h23',
})

onMounted(async () => {
  dialog.value?.showModal()
  try {
    roster.value = await fetchAdminSessionRoster(props.sessionId)
    await loadCopays()
  } catch {
    failed.value = true
  }
})
</script>

<template>
  <dialog
    ref="dialog"
    aria-labelledby="session-roster-title"
    class="m-auto max-h-[85dvh] w-[calc(100%-2rem)] max-w-lg overflow-y-auto rounded-xl border border-gray-200 bg-white p-4 text-gray-900 shadow-xl backdrop:bg-black/40"
    @close="emit('close')"
  >
    <div class="flex items-center justify-between gap-3">
      <h2 id="session-roster-title" class="text-lg font-bold">場次名單</h2>
      <button
        type="button"
        class="min-h-11 rounded border border-gray-300 px-3 text-sm"
        @click="dialog?.close()"
      >
        關閉
      </button>
    </div>
    <p v-if="failed" role="alert" class="mt-3 text-sm text-red-700">無法載入這堂的名單。</p>
    <p v-else-if="!roster" role="status" class="mt-3 text-sm text-gray-600">載入名單中…</p>
    <template v-else>
      <p class="mt-3 font-semibold">
        {{ roster.class_code ? `${roster.class_code}｜` : '' }}{{ roster.class_name }}
      </p>
      <p class="mt-1 text-sm text-gray-700">
        {{ roster.session_date }} {{ taipeiTime.format(new Date(roster.start_at)) }}–{{
          taipeiTime.format(new Date(roster.end_at))
        }}
        <strong v-if="roster.status === 'cancelled'" class="ml-2 text-red-700">停課</strong>
      </p>
      <dl class="mt-4 grid grid-cols-3 gap-2 rounded bg-gray-50 p-3 text-sm">
        <div><dt>預計到課</dt><dd class="font-bold">{{ roster.expected_attendees }} 人</dd></div>
        <div><dt>容量</dt><dd class="font-bold">{{ roster.capacity }} 席</dd></div>
        <div><dt>剩餘席數</dt><dd class="font-bold">{{ roster.remaining_seats }} 席</dd></div>
      </dl>
      <section v-for="group in groups" :key="group.key" class="mt-4 border-t border-gray-200 pt-3">
        <h3 class="font-semibold">{{ group.label }}（{{ roster[group.key].length }}）</h3>
        <p v-if="!roster[group.key].length" class="mt-1 text-sm text-gray-600">目前無人</p>
        <ul v-else class="mt-1 divide-y divide-gray-100 text-sm">
          <li
            v-for="(student, index) in roster[group.key]"
            :key="index"
            class="flex flex-wrap items-center justify-between gap-x-3 gap-y-1 py-2"
          >
            <span class="min-w-0 break-words">{{ student.name }}</span>
            <span
              v-if="student.payment_label"
              class="rounded px-2 py-1 text-xs font-medium"
              :class="student.payment_label === '已付款' ? 'bg-green-50 text-green-800' : 'bg-amber-50 text-amber-800'"
            >
              {{ student.payment_label }}
            </span>
          </li>
        </ul>
      </section>
      <section v-if="copays.length || copayFailed" class="mt-4 border-t border-gray-200 pt-3">
        <h3 class="font-semibold">補課差額（每筆 NT$150）</h3>
        <p v-if="copayFailed" role="alert" class="py-2 text-sm text-red-700">
          無法確認補差額資料，請重新開啟名單查核。
        </p>
        <ul v-else class="divide-y divide-gray-100 text-sm">
          <li v-for="copay in copays" :key="copay.id" class="flex flex-wrap items-center gap-2 py-2">
            <span>
              {{ copay.name }}・{{ copayLabels[copay.status] }}
              <template v-if="copay.payment_method === 'bank_transfer'">
                ・匯款末五碼 {{ copay.payment_reference }}
              </template>
              <template v-else-if="copay.payment_method === 'line_pay'">・LINE Pay 已登記</template>
            </span>
            <button
              v-if="copay.status === 'unpaid' || copay.status === 'cancelled' || copay.status === 'refund_due'"
              type="button"
              class="min-h-11 rounded border border-gray-300 px-3 disabled:opacity-50"
              :disabled="savingCopay"
              @click="recordCopay(copay, copay.status === 'refund_due' ? 'refund' : 'receive')"
            >
              {{ copay.status === 'refund_due' ? '登記已退款' : '登記已收款' }}
            </button>
          </li>
        </ul>
      </section>
    </template>
  </dialog>
</template>
