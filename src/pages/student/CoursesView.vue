<script setup lang="ts">
/**
 * 公開課程瀏覽 + 多選期課報名頁（Registration MVP 核心路徑）。
 *
 * 任何人都可以瀏覽（含名額顯示，僅供參考）；只有登入的學生可以勾選送出。
 * 送出後採「全部成功或全部失敗」（REGISTRATION_MVP_PLAN.md 第 C 節），
 * 失敗時不建立任何資料，可直接調整勾選後重新送出（重新送出一律使用
 * 新產生的 idempotency key）。
 */
import { computed, ref, onMounted, onUnmounted, watch } from 'vue'
import { useRouter } from 'vue-router'
import { useAuth } from '@/composables/useAuth'
import { fetchOpenClasses } from '@/services/classes'
import {
  fetchPublicClassSessions,
  type PublicClassSession,
} from '@/services/classSessions'
import {
  submitFullTermRegistrations,
  previewFullTermPrice,
  type FullTermPricePreview,
  generateIdempotencyKey,
  fetchOpenSingleSessionOptions,
  submitSingleSessionRegistration,
  type SingleSessionOption,
} from '@/services/registrations'
import type {
  ClassWithAvailability,
  SubmitRegistrationsResult,
} from '@/types/database'

const { isLoggedIn, isAdmin } = useAuth()
const router = useRouter()

const classes = ref<ClassWithAvailability[]>([])
const now = ref(Date.now())
let openingClock: ReturnType<typeof setInterval> | undefined
const taipeiOpeningTime = new Intl.DateTimeFormat('zh-TW', {
  timeZone: 'Asia/Taipei',
  month: 'numeric',
  day: 'numeric',
  hour: '2-digit',
  minute: '2-digit',
  hourCycle: 'h23',
})
const hasBookableFullTerm = computed(() => classes.value.some(canRegisterFullTerm))
// Weekdays use 0=Sunday, 1=Monday ... 6=Saturday in the database.
function earliestWeekday(weekdays: number[]) {
  return weekdays.reduce(
    (first, day) => Number.isInteger(day) && day >= 0 && day <= 6
      ? Math.min(first, day === 0 ? 7 : day)
      : first,
    8,
  )
}

function compareWeeklySchedule(a: ClassWithAvailability, b: ClassWithAvailability) {
  return earliestWeekday(a.weekdays) - earliestWeekday(b.weekdays)
    || a.start_time.localeCompare(b.start_time)
}

const fullTermGroups = computed(() => [
  {
    closed: false,
    classes: classes.value.filter((cls) => cls.is_open_for_registration)
      .sort(compareWeeklySchedule),
  },
  {
    closed: true,
    classes: classes.value.filter((cls) => !cls.is_open_for_registration)
      .sort(compareWeeklySchedule),
  },
])
const sessionsByClass = ref<Record<string, PublicClassSession[]>>({})
const selected = ref<Set<string>>(new Set())
const termPrice = ref<FullTermPricePreview | null>(null)
const termPriceError = ref(false)
const termPriceRefresh = ref(0)
const currency = new Intl.NumberFormat('zh-TW', { style: 'currency', currency: 'TWD', maximumFractionDigits: 0 })

watch([selected, termPriceRefresh], async ([selection], _, onCleanup) => {
  termPrice.value = null
  termPriceError.value = false
  if (!selection.size) return

  let cancelled = false
  onCleanup(() => { cancelled = true })
  try {
    const preview = await previewFullTermPrice([...selection])
    if (!cancelled) termPrice.value = preview
  } catch {
    if (!cancelled) termPriceError.value = true
  }
})

const loading = ref(true)
const loadError = ref('')
const submitting = ref(false)
const result = ref<SubmitRegistrationsResult | null>(null)
const singleSessions = ref<SingleSessionOption[]>([])
const bookingSessionId = ref<string | null>(null)
const singleMessage = ref('')

const FAILURE_REASON_TEXT: Record<string, string> = {
  not_found: '課程不存在',
  not_open: '目前未開放報名',
  already_registered: '你已經報名過這堂課',
  full: '名額已滿',
}

async function loadClasses() {
  loading.value = true
  loadError.value = ''

  try {
    classes.value = await fetchOpenClasses()

    const sessions = await fetchPublicClassSessions(
      classes.value.map((cls) => cls.id),
    )

    sessionsByClass.value = sessions.reduce<
      Record<string, PublicClassSession[]>
    >((acc, session) => {
      if (!acc[session.class_id]) {
        acc[session.class_id] = []
      }

      acc[session.class_id].push(session)
      return acc
    }, {})
    if (!isAdmin.value) {
      singleSessions.value = await fetchOpenSingleSessionOptions()
    }
  } catch (err) {
    loadError.value = err instanceof Error ? err.message : '課程載入失敗'
  } finally {
    loading.value = false
  }
}

async function bookSingleSession(option: SingleSessionOption) {
  if (!isLoggedIn.value || isAdmin.value) return
  if ((!option.prepay && option.no_show_count >= 2) || option.remaining_seats <= 0) return
  bookingSessionId.value = option.session_id
  singleMessage.value = ''
  try {
    await submitSingleSessionRegistration(option.session_id, option.prepay)
    if (option.prepay) {
      await router.push({
        name: 'my-registrations',
        query: { registered: '1', session: option.session_id },
      })
      return
    }
    singleMessage.value = '單堂報名成功，請於現場使用 LINE Pay。'
    singleSessions.value = await fetchOpenSingleSessionOptions()
  } catch (err) {
    singleMessage.value = err instanceof Error ? err.message : '單堂報名失敗'
  } finally {
    bookingSessionId.value = null
  }
}

function formatWeekdays(weekdays: number[]) {
  const labels: Record<number, string> = {
    0: '週日',
    1: '週一',
    2: '週二',
    3: '週三',
    4: '週四',
    5: '週五',
    6: '週六',
  }

  return weekdays.map((day) => labels[day] ?? '').filter(Boolean).join('、')
}
function formatSessionDate(date: string) {
  const [year, month, day] = date.split('-').map(Number)

  if (!year || !month || !day) {
    return date
  }

  const localDate = new Date(year, month - 1, day)

  const weekday = new Intl.DateTimeFormat('zh-TW', {
    weekday: 'short',
  }).format(localDate)

  return `${month}/${day}（${weekday}）`
}

function googleMapsUrl(address: string) {
  const baseUrl = ['https:', '//www.google.com', '/maps/search/'].join('')
  return `${baseUrl}?api=1&query=${encodeURIComponent(address)}`
}

function scheduledSessions(classId: string) {
  return (sessionsByClass.value[classId] ?? []).filter(
    (session) => session.status === 'scheduled',
  )
}

function cancelledSessions(classId: string) {
  return (sessionsByClass.value[classId] ?? []).filter(
    (session) => session.status === 'cancelled',
  )
}

function isScheduledFullTerm(cls: ClassWithAvailability) {
  return cls.is_open_for_registration && !!cls.full_term_registration_opens_at &&
    Date.parse(cls.full_term_registration_opens_at) > now.value
}

function canRegisterFullTerm(cls: ClassWithAvailability) {
  return cls.is_open_for_registration && !isScheduledFullTerm(cls) && cls.remaining_seats !== 0
}

function toggleSelect(classId: string) {
  const cls = classes.value.find((item) => item.id === classId)

  if (!cls || !canRegisterFullTerm(cls)) return

  if (selected.value.has(classId)) {
    selected.value.delete(classId)
  } else {
    selected.value.add(classId)
  }

  selected.value = new Set(selected.value)
}

async function handleSubmit() {
  if (selected.value.size === 0 || !termPrice.value) return

  submitting.value = true
  result.value = null

  try {
    result.value = await submitFullTermRegistrations(
      Array.from(selected.value),
      generateIdempotencyKey(),
    )

    if (result.value.success) {
      selected.value = new Set()
      await router.push({
        name: 'my-registrations',
        query: { registered: '1', orders: result.value.order_ids },
      })
    }
  } catch (err) {
    result.value = {
      success: false,
      failures: [],
      order_ids: [],
      registration_ids: [],
    }

    loadError.value =
      err instanceof Error ? err.message : '報名送出失敗，請稍後再試'
  } finally {
    submitting.value = false
  }
}

onMounted(() => {
  openingClock = setInterval(() => { now.value = Date.now() }, 1000)
  void loadClasses()
})
onUnmounted(() => clearInterval(openingClock))
</script>

<template>
  <section class="mx-auto max-w-2xl">
    <h1 class="text-xl font-bold text-gray-900">課程資訊與報名</h1>
    <p class="mt-2 text-sm text-gray-600">
      報名前請先查看
      <RouterLink to="/courses/faq" class="font-medium text-pink-700 underline">課程報名常見問題與退費規則</RouterLink>。
    </p>

    <p v-if="!isLoggedIn" class="mt-2 text-sm text-gray-600">
      <RouterLink to="/login" class="underline">登入</RouterLink>
      或
      <RouterLink to="/register" class="underline">註冊</RouterLink>
      後即可選課報名。
    </p>

    <p v-if="loading" class="mt-4 text-sm text-gray-500">載入中...</p>

    <p v-if="loadError" class="mt-4 text-sm text-red-600">
      {{ loadError }}
    </p>

    <p v-if="!loading && !loadError && !hasBookableFullTerm" class="mt-4 text-sm text-gray-500">
      目前沒有可報名的期課
    </p>

    <template v-if="!loading">
      <template v-for="group in fullTermGroups" :key="String(group.closed)">
        <component
          :is="group.closed ? 'details' : 'div'"
          v-if="group.classes.length"
          class="mt-4"
          :class="{ 'rounded border border-gray-200 bg-white p-4': group.closed }"
        >
          <summary v-if="group.closed" class="cursor-pointer py-2 font-medium text-gray-900">
            已截止期課
          </summary>
          <ul class="space-y-3" :class="{ 'mt-2': group.closed }">
      <li
        v-for="cls in group.classes"
        :key="cls.id"
        class="rounded border border-gray-200 bg-white p-4"
      >
        <details>
          <summary class="cursor-pointer py-2 font-medium text-gray-900">
            <span>{{ cls.class_code ? `${cls.class_code}｜` : '' }}{{ cls.name }}</span>
            <span
              v-if="selected.has(cls.id)"
              class="ml-2 rounded bg-rose-50 px-2 py-1 text-xs font-bold text-rose-800"
            >
              已選取
            </span>
            <span class="mt-1 flex flex-wrap items-baseline gap-x-3 gap-y-1 text-sm font-normal">
              <span class="text-gray-600">
                {{ formatWeekdays(cls.weekdays) }}
                {{ cls.start_time.slice(0, 5) }}–{{ cls.end_time.slice(0, 5) }}
              </span>
              <span v-if="!cls.is_open_for_registration" class="font-medium text-amber-800">
                期課報名已截止
              </span>
              <span v-else-if="isScheduledFullTerm(cls) && cls.full_term_registration_opens_at" class="font-medium text-amber-800">
                {{ taipeiOpeningTime.format(new Date(cls.full_term_registration_opens_at)) }} 開放報名（台北時間）
              </span>
              <span v-else-if="cls.remaining_seats === 0" class="font-medium text-red-700">
                已額滿
              </span>
              <span v-else class="font-medium text-green-800">開放報名</span>
            </span>
          </summary>

          <div class="mt-2 border-t border-gray-200 pt-3">
          <p class="text-sm text-gray-500">
            {{ cls.venue_name }} ・ {{ cls.term_name }}
          </p>

          <a
            v-if="cls.venue_address"
            :href="googleMapsUrl(cls.venue_address)"
            target="_blank"
            rel="noopener noreferrer"
            class="mt-1 inline-flex items-start gap-1 text-sm text-pink-700 transition hover:text-pink-800 hover:underline"
            :aria-label="`在 Google 地圖查看 ${cls.venue_name} 地址`"
          >
            <span aria-hidden="true">📍</span>
            <span>{{ cls.venue_address }}</span>
          </a>

          <p class="mt-1 text-sm font-medium text-gray-800">
            上課共 {{ scheduledSessions(cls.id).length + cancelledSessions(cls.id).filter((session) => session.postponement_pending).length }} 堂 ・
            整期 NT$ {{ cls.full_term_price }}
          </p>

          <p v-if="!cls.is_open_for_registration" class="mt-2 text-sm text-amber-800">
            單堂報名將於上課前視剩餘名額開放。
          </p>

          <p
            v-if="scheduledSessions(cls.id).length > 0"
            class="mt-2 text-sm text-gray-600"
          >
            上課日期：
            {{
              scheduledSessions(cls.id)
                .map((session) => session.original_session_date && session.original_session_date !== session.session_date
                  ? `${formatSessionDate(session.original_session_date)} → ${formatSessionDate(session.session_date)}`
                  : formatSessionDate(session.session_date))
                .join('、')
            }}
          </p>

          <p
            v-if="cancelledSessions(cls.id).length > 0"
            class="mt-1 text-sm text-red-600"
          >
            {{
              cancelledSessions(cls.id)
                .map((session) => `${formatSessionDate(session.session_date)} ${session.postponement_pending ? '停課・順延日期待定' : '停課'}`)
                .join('、')
            }}
          </p>

          <p
            v-if="(sessionsByClass[cls.id] ?? []).length === 0"
            class="mt-2 text-sm text-amber-600"
          >
            尚未設定實際上課日期
          </p>

          <p
            class="mt-1 text-sm"
            :class="
              cls.remaining_seats === 0
                ? 'text-red-600'
                : 'text-gray-500'
            "
          >
            期課剩餘名額：{{ cls.remaining_seats ?? '—' }}（僅供參考）
          </p>
            <label v-if="isLoggedIn && !isAdmin" class="flex min-h-11 items-center gap-2 text-sm">
              <input
                type="checkbox"
                :checked="selected.has(cls.id)"
                :disabled="!canRegisterFullTerm(cls)"
                @change="toggleSelect(cls.id)"
              />
              勾選報名
            </label>
          </div>
        </details>
      </li>
          </ul>
        </component>
      </template>
    </template>

    <div
      v-if="isLoggedIn && !isAdmin && classes.length > 0"
      class="mt-6"
    >
      <div v-if="selected.size > 0" class="mb-4 rounded border border-gray-200 p-4 text-sm" aria-live="polite">
        <template v-if="termPrice">
          <p>原價合計 {{ currency.format(termPrice.subtotal) }}</p>
          <p>適用折扣 {{ termPrice.percentages.map((percent) => percent === 100 ? '原價' : `${percent} 折`).join('、') }}</p>
          <p class="font-semibold">折後應付 {{ currency.format(termPrice.total) }}</p>
          <p class="mt-2 text-gray-600">報名後 48 小時內完成付款並回報。</p>
        </template>
        <template v-else-if="termPriceError">
          <p>目前無法試算金額。</p>
          <button type="button" class="underline" @click="termPriceRefresh++">重新試算</button>
        </template>
        <p v-else>正在試算金額…</p>
      </div>
      <button
        type="button"
        :disabled="!termPrice || submitting"
        class="rounded bg-gray-900 px-4 py-2 text-white disabled:opacity-50"
        @click="handleSubmit"
      >
        {{
          submitting
            ? '送出中...'
            : `送出報名（已選 ${selected.size} 堂）`
        }}
      </button>
    </div>

    <div
      v-if="result"
      class="mt-6 rounded border p-4"
      :class="
        result.success
          ? 'border-green-300 bg-green-50'
          : 'border-red-300 bg-red-50'
      "
    >
      <template v-if="result.success">
        <p class="font-semibold text-green-800">
          報名已送出，名額已為你保留！
        </p>

        <ul class="mt-2 list-disc pl-5 text-sm text-green-800">
          <li
            v-for="c in result.classes"
            :key="c.registration_id"
          >
            {{ c.class_name }}
          </li>
        </ul>

        <p class="mt-3 text-sm text-green-800">
          請前往「我的報名」查看付款資訊並完成付款。
        </p>

        <RouterLink
          to="/my-registrations"
          class="mt-4 inline-block rounded bg-green-700 px-4 py-2 text-sm font-medium text-white"
        >
          前往付款
        </RouterLink>
      </template>

      <template v-else>
        <p class="font-medium text-red-800">
          報名未成立（全部成功或全部失敗，尚未建立任何一堂課的報名）
        </p>

        <ul
          v-if="result.failures.length > 0"
          class="mt-2 list-disc pl-5 text-sm text-red-800"
        >
          <li
            v-for="f in result.failures"
            :key="f.class_id"
          >
            {{ f.class_name ?? f.class_id }}：
            {{ FAILURE_REASON_TEXT[f.reason] ?? f.reason }}
          </li>
        </ul>

        <p
          v-else
          class="mt-2 text-sm text-red-800"
        >
          {{ loadError }}
        </p>

        <p class="mt-2 text-sm text-red-700">
          請調整勾選後重新送出。
        </p>
      </template>
    </div>

    <section v-if="!isAdmin" class="mt-8 border-t border-gray-200 pt-6">
      <h2 class="text-lg font-bold text-gray-900">單堂報名</h2>
      <p class="mt-1 text-sm text-gray-600">
        一般單堂於課前 36 小時開放，加開課可提早報名，皆於課前 90 分鐘截止。加開預付單堂於課前 3 小時起改採到場 LINE Pay。
      </p>
      <p v-if="singleMessage" class="mt-3 text-sm text-pink-700">{{ singleMessage }}</p>
      <ul class="mt-4 space-y-3">
        <li
          v-for="option in singleSessions"
          :key="option.session_id"
          class="rounded-xl border border-gray-200 p-4"
        >
          <p class="font-bold text-gray-900">
            {{ option.class_code ? `${option.class_code}｜` : '' }}{{ option.class_name }}
          </p>
          <p class="mt-1 text-sm text-gray-600">
            {{ option.venue_name }}・{{ new Date(option.start_at).toLocaleString('zh-TW', { timeZone: 'Asia/Taipei', hour12: false }) }}
          </p>
          <p class="mt-1 text-sm text-gray-600">
            NT$ {{ option.price }}・本堂剩餘 {{ option.remaining_seats }} 席
          </p>
          <p v-if="option.prepay" class="mt-2 text-sm text-gray-700">
            {{ option.prepay_line_only
              ? '可銀行轉帳或課前 LINE Pay，報名後 60 分鐘內付款並回報。'
              : '可銀行轉帳或課前 LINE Pay，報名後 24 小時內付款並回報。' }}
            逾期未回報將釋出名額。
          </p>
          <div v-if="!isLoggedIn" class="mt-3 flex flex-wrap items-center gap-4 text-sm">
            <RouterLink to="/login" class="rounded-xl bg-pink-700 px-4 py-3 font-bold text-white">
              登入報名
            </RouterLink>
            <RouterLink to="/register" class="font-medium text-pink-700 underline">註冊帳號</RouterLink>
          </div>
          <button
            v-else
            type="button"
            class="mt-3 min-h-11 rounded-xl bg-pink-700 px-4 py-2 text-sm font-bold text-white disabled:opacity-50"
            :disabled="option.remaining_seats <= 0 || (!option.prepay && option.no_show_count >= 2) || bookingSessionId === option.session_id"
            @click="bookSingleSession(option)"
          >
            {{
              (!option.prepay && option.no_show_count >= 2)
                ? '現場付款已停用'
                : bookingSessionId === option.session_id ? '報名中...' : option.prepay ? '報名並於課前付款' : '到場 LINE Pay 報名'
            }}
          </button>
        </li>
      </ul>
      <p v-if="singleSessions.length === 0" class="mt-3 text-sm text-gray-500">
        目前沒有開放中的單堂場次。
      </p>
    </section>
  </section>
</template>




