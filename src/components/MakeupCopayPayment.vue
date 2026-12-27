<script setup lang="ts">
import { onMounted, ref } from 'vue'
import { reportMakeupCopay, type MakeupBooking } from '@/services/leaveMakeup'
import { fetchVenuePaymentSettings, type VenuePaymentSettings } from '@/services/paymentSettings'

const props = defineProps<{ booking: MakeupBooking; venueId: string; disabled: boolean }>()
const emit = defineEmits<{ reported: [] }>()
const settings = ref<VenuePaymentSettings | null>(null)
const reference = ref(props.booking.payment_reference ?? '')
const loading = ref(true)
const saving = ref(false)
const error = ref('')
const time = new Intl.DateTimeFormat('zh-TW', {
  timeZone: 'Asia/Taipei', dateStyle: 'medium', timeStyle: 'short', hourCycle: 'h23',
})

onMounted(async () => {
  try {
    settings.value = await fetchVenuePaymentSettings(props.venueId)
  } catch {
    error.value = '付款方式載入失敗，請重新整理。'
  } finally {
    loading.value = false
  }
})

async function report(method: 'bank_transfer' | 'line_pay') {
  if (saving.value || props.disabled) return
  error.value = ''
  const lastFive = reference.value.trim()
  if (method === 'bank_transfer' && !/^[0-9]{5}$/.test(lastFive)) {
    error.value = '請輸入正確的匯款帳號末五碼。'
    return
  }
  saving.value = true
  try {
    await reportMakeupCopay(props.booking.id, method, method === 'bank_transfer' ? lastFive : null)
    emit('reported')
  } catch (cause) {
    if (typeof cause === 'object' && cause !== null && 'message' in cause
      && cause.message === 'makeup_copay_report_closed') {
      error.value = '已超過付款回報期限。'
      return
    }
    error.value = '回報未成功，請確認預約狀態及付款方式後再試。'
    emit('reported')
  } finally {
    saving.value = false
  }
}
</script>

<template>
  <div class="space-y-3 rounded-lg border border-gray-200 bg-gray-50 p-3">
    <p v-if="booking.copay_report_due_at && !booking.payment_method" class="font-medium">
      請於 {{ time.format(new Date(booking.copay_report_due_at)) }} 前付款並回報，逾期將取消預約並退回點數。
    </p>
    <p v-if="loading" role="status">載入付款方式中…</p>
    <template v-else-if="settings?.is_active && (settings.bank_account?.trim() || settings.line_pay_instructions?.trim())">
      <div v-if="settings.bank_account?.trim()" class="space-y-2">
        <p class="font-semibold">銀行轉帳</p>
        <p>{{ settings.bank_name }} {{ settings.bank_code }}</p>
        <p>帳號 {{ settings.bank_account }}</p>
        <form class="flex flex-wrap items-end gap-2" @submit.prevent="report('bank_transfer')">
          <label>
            匯款帳號末五碼
            <input v-model="reference" inputmode="numeric" maxlength="5"
              class="mt-1 block rounded border border-gray-300 p-2" />
          </label>
          <button type="submit" :disabled="disabled || saving" class="min-h-10 rounded border px-3 disabled:opacity-50">
            回報匯款
          </button>
        </form>
      </div>
      <div v-if="settings.line_pay_instructions?.trim()" class="space-y-2">
        <p class="font-semibold">LINE Pay</p>
        <p class="whitespace-pre-line break-words">{{ settings.line_pay_instructions }}</p>
        <button type="button" :disabled="disabled || saving" class="min-h-10 rounded border px-3 disabled:opacity-50"
          @click="report('line_pay')">
          登記 LINE Pay 付款
        </button>
      </div>
    </template>
    <p v-else-if="!error">此場地尚未提供付款資訊。</p>
    <p v-if="booking.payment_method" role="status" class="font-medium text-amber-800">
      {{ booking.payment_method === 'bank_transfer' ? `已回報匯款末五碼 ${booking.payment_reference}` : '已登記 LINE Pay' }}，待老師確認收款。
    </p>
    <p v-if="error" role="alert" class="text-red-700">{{ error }}</p>
  </div>
</template>
