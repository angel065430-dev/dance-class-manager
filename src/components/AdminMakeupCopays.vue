<script setup lang="ts">
import { computed, onMounted, ref, watch } from 'vue'
import { fetchAdminMakeupCopays, recordAdminMakeupCopay, type AdminMakeupCopay } from '@/services/adminClassSessions'

const props = defineProps<{ sessionId?: string }>()
const copays = ref<AdminMakeupCopay[]>([])
const copayFailed = ref(false)
const loading = ref(true)
const view = ref<'pending' | 'history'>('pending')
const page = ref(1)
const pageSize = 10
const pending = computed(() => copays.value.filter(({ status }) => status === 'unpaid' || status === 'refund_due'))
const history = computed(() => copays.value.filter(({ status }) => status !== 'unpaid' && status !== 'refund_due'))
const selected = computed(() => view.value === 'pending' ? pending.value : history.value)
const pageCount = computed(() => Math.max(1, Math.ceil(selected.value.length / pageSize)))
const visible = computed(() => selected.value.slice((page.value - 1) * pageSize, page.value * pageSize))
watch(view, () => { page.value = 1 })
watch(pageCount, (count) => { page.value = Math.min(page.value, count) })
const savingCopay = ref(false)
const time = new Intl.DateTimeFormat('zh-TW', {
  timeZone: 'Asia/Taipei', dateStyle: 'medium', timeStyle: 'short', hourCycle: 'h23',
})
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
  } finally {
    loading.value = false
  }
}

async function recordCopay(copay: AdminMakeupCopay, action: 'receive' | 'refund') {
  if ((action === 'receive' && copay.status !== 'unpaid')
    || (action === 'refund' && copay.status !== 'refund_due')) return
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
onMounted(loadCopays)
</script>

<template>
  <section v-if="!sessionId || copays.length || copayFailed" class="mt-4 border-t border-gray-200 pt-3">
    <h3 class="font-semibold">補課差額（每筆 NT$150）</h3>
    <div v-if="copays.length" class="my-2 flex gap-2 text-sm">
      <button
        v-for="tab in (['pending', 'history'] as const)"
        :key="tab"
        type="button"
        :aria-pressed="view === tab"
        class="rounded border px-3 py-1.5"
        :class="view === tab ? 'border-gray-900 bg-gray-900 text-white' : 'border-gray-300'"
        @click="view = tab"
      >
        {{ tab === 'pending' ? `待處理（${pending.length}）` : '歷史紀錄' }}
      </button>
    </div>
    <p v-if="loading" role="status" class="py-2 text-sm text-gray-600">載入補課差額…</p>
    <p v-else-if="copayFailed" role="alert" class="py-2 text-sm text-red-700">
      無法確認補差額資料，請重新整理查核。
    </p>
    <p v-else-if="!visible.length" class="py-2 text-sm text-gray-600">
      {{ view === 'pending' ? '目前沒有待處理的補課差額。' : '目前沒有歷史紀錄。' }}
    </p>
    <ul v-else class="divide-y divide-gray-100 text-sm">
      <li v-for="copay in visible" :key="copay.id" class="flex flex-wrap items-center gap-2 py-2">
        <span>
          <template v-if="copay.start_at">
            {{ copay.class_name }}・{{ time.format(new Date(copay.start_at)) }}<br />
          </template>
          {{ copay.name }}・{{ copay.copay_expired && copay.status === 'cancelled'
            ? '逾期未回報，已取消'
            : copay.status === 'unpaid' && copay.payment_method ? '待核帳' : copayLabels[copay.status] }}
          <template v-if="copay.status === 'unpaid' && !copay.payment_method && copay.copay_report_due_at">
            ・回報截止 {{ time.format(new Date(copay.copay_report_due_at)) }}
          </template>
          <template v-if="copay.payment_method === 'bank_transfer'">
            ・匯款末五碼 {{ copay.payment_reference }}
          </template>
          <template v-else-if="copay.payment_method === 'line_pay'">・LINE Pay 已登記</template>
        </span>
        <button
          v-if="copay.status === 'unpaid' || copay.status === 'refund_due'"
          type="button"
          class="min-h-11 rounded border border-gray-300 px-3 disabled:opacity-50"
          :disabled="savingCopay"
          @click="recordCopay(copay, copay.status === 'refund_due' ? 'refund' : 'receive')"
        >
          {{ copay.status === 'refund_due' ? '登記已退款' : '登記已收款' }}
        </button>
      </li>
    </ul>
    <nav v-if="!copayFailed && pageCount > 1" class="mt-2 flex items-center gap-3 text-sm" aria-label="補課差額分頁">
      <button type="button" class="rounded border px-3 py-1.5 disabled:opacity-50" :disabled="page === 1" @click="page--">上一頁</button>
      <span>{{ page }} / {{ pageCount }}</span>
      <button type="button" class="rounded border px-3 py-1.5 disabled:opacity-50" :disabled="page === pageCount" @click="page++">下一頁</button>
    </nav>
  </section>
</template>
