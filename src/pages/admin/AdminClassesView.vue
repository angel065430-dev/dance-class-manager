<script setup lang="ts">
import { computed, onMounted, ref } from 'vue'
import AdminClassSessionsPanel from '@/components/AdminClassSessionsPanel.vue'
import AdminDailySessionAttendance from '@/components/AdminDailySessionAttendance.vue'
import {
  createAdminClass,
  deleteUnregisteredClass,
  fetchAdminClasses,
  fetchAdminTerms,
  fetchAdminVenues,
  updateAdminClass,
} from '@/services/adminClasses'
import type { DanceClass, Term, Venue } from '@/types/database'
import { fetchRegistrationSettings, updateRegistrationSettings, type DiscountTier } from '@/services/registrationSettings'

const venues = ref<Venue[]>([])
const terms = ref<Term[]>([])
const classes = ref<DanceClass[]>([])
const sortedClasses = computed(() => [...classes.value].sort(compareWeeklySchedule))

function earliestWeekday(weekdays: number[]) {
  return weekdays.reduce(
    (first, day) => Number.isInteger(day) && day >= 0 && day <= 6
      ? Math.min(first, day === 0 ? 7 : day)
      : first,
    8,
  )
}

function compareWeeklySchedule(a: DanceClass, b: DanceClass) {
  return earliestWeekday(a.weekdays) - earliestWeekday(b.weekdays)
    || a.start_time.localeCompare(b.start_time)
}
const loading = ref(true)
const errorMessage = ref('')
const saving = ref(false)
const saveErrorMessage = ref('')
const deletedClassMessage = ref('')
const deletingClass = ref(false)
const discountEnabled = ref(true)
const discountTiers = ref<DiscountTier[]>([])
const discountSaving = ref(false)
const discountMessage = ref('')
const discountError = ref('')

const showCreateForm = ref(false)

const editingClassId = ref<string | null>(null)
const managingSessionsClass = ref<DanceClass | null>(null)
function openSessionsPanel(danceClass: DanceClass) {
  managingSessionsClass.value = danceClass
}
function closeSessionsPanel() {
  managingSessionsClass.value = null
}

const editClass = ref({
  venue_id: '',
  term_id: '',
  name: '',
  class_code: '',
  weekday: 1,
  start_time: '20:30',
  end_time: '21:20',
  capacity: 15,
  full_term_price: 0,
  single_session_enabled: false,
  single_session_prepay: false,
  single_session_opening_mode: 'standard' as NonNullable<DanceClass['single_session_opening_mode']>,
  single_session_opens_at: '',
  single_session_price: null as number | null,
  makeup_points: null as number | string | null,
  full_term_registration_opens_at: '',
  is_open_for_registration: false,
  is_active: true,
})

const newClass = ref({
  venue_id: '',
  term_id: '',
  name: '',
  class_code: '',
  weekday: 1,
  start_time: '20:30',
  end_time: '21:20',
  capacity: 15,
  full_term_price: 0,
  single_session_enabled: false,
  single_session_prepay: false,
  single_session_opening_mode: 'standard' as NonNullable<DanceClass['single_session_opening_mode']>,
  single_session_opens_at: '',
  single_session_price: null as number | null,
  makeup_points: null as number | string | null,
  full_term_registration_opens_at: '',
  is_open_for_registration: false,
  is_active: true,
})

const WEEKDAY_TEXT: Record<number, string> = {
  0: '日',
  1: '一',
  2: '二',
  3: '三',
  4: '四',
  5: '五',
  6: '六',
}

const venueMap = computed(() => new Map(venues.value.map((venue) => [venue.id, venue])))
const termMap = computed(() => new Map(terms.value.map((term) => [term.id, term])))

const availableTerms = computed(() => {
  if (!newClass.value.venue_id) return terms.value
  return terms.value.filter((term) => term.venue_id === newClass.value.venue_id)
})

const editAvailableTerms = computed(() => {
  if (!editClass.value.venue_id) return terms.value
  return terms.value.filter((term) => term.venue_id === editClass.value.venue_id)
})

function formatWeekdays(weekdays: number[]) {
  return weekdays.map((day) => `週${WEEKDAY_TEXT[day] ?? day}`).join('、')
}

function formatTime(time: string) {
  return time.slice(0, 5)
}

function formatPrice(price: number | null) {
  if (price === null) return '未設定'
  return `NT$${Number(price).toLocaleString('zh-TW')}`
}

function openCreateForm() {
  showCreateForm.value = true
}

function closeCreateForm() {
  showCreateForm.value = false
}

function openEditForm(danceClass: DanceClass) {
  saveErrorMessage.value = ''
  editingClassId.value = danceClass.id

  editClass.value = {
    venue_id: danceClass.venue_id,
    term_id: danceClass.term_id,
    name: danceClass.name,
    class_code: danceClass.class_code ?? '',
    weekday: danceClass.weekdays[0] ?? 1,
    start_time: formatTime(danceClass.start_time),
    end_time: formatTime(danceClass.end_time),
    capacity: danceClass.capacity,
    full_term_price: danceClass.full_term_price,
    single_session_enabled: danceClass.single_session_enabled ?? false,
    single_session_prepay: danceClass.single_session_prepay ?? false,
    single_session_opening_mode: danceClass.single_session_opening_mode ?? 'standard',
    single_session_opens_at: danceClass.single_session_opens_at
      ? new Date(Date.parse(danceClass.single_session_opens_at) + 8 * 3600000).toISOString().slice(0, 16)
      : '',
    single_session_price: danceClass.single_session_price,
    makeup_points: danceClass.makeup_point_units == null ? null : danceClass.makeup_point_units / 2,
    full_term_registration_opens_at: danceClass.full_term_registration_opens_at
      ? new Date(Date.parse(danceClass.full_term_registration_opens_at) + 8 * 3600000).toISOString().slice(0, 16)
      : '',
    is_open_for_registration: danceClass.is_open_for_registration,
    is_active: danceClass.is_active,
  }
}

function closeEditForm() {
  editingClassId.value = null
  saveErrorMessage.value = ''
}


function makeupUnits(value: number | string | null) {
  if (value === null || value === '') return null
  const units = Number(value) * 2
  if (!Number.isInteger(units) || units <= 0 || units > 2147483647) {
    throw new Error('每堂點數須大於 0，並以 0.5 點為單位。')
  }
  return units
}

async function saveNewClass() {
  saveErrorMessage.value = ''

  if (
    !newClass.value.venue_id ||
    !newClass.value.term_id ||
    !newClass.value.name.trim()
  ) {
    saveErrorMessage.value = '請填寫場地、期別與課程名稱'
    return
  }

  if (newClass.value.capacity <= 0) {
    saveErrorMessage.value = '名額必須大於 0'
    return
  }

  if (newClass.value.full_term_price < 0) {
    saveErrorMessage.value = '期課費用不可小於 0'
    return
  }
  if (newClass.value.single_session_enabled &&
      (newClass.value.single_session_price === null || !Number.isFinite(newClass.value.single_session_price) ||
        newClass.value.single_session_price < 0)) {
    saveErrorMessage.value = '請輸入有效的單堂價格'
    return
  }

  saving.value = true

  try {
    const venue = venueMap.value.get(newClass.value.venue_id)

    const created = await createAdminClass({
      venue_id: newClass.value.venue_id,
      term_id: newClass.value.term_id,
      name: newClass.value.name,
      class_code: newClass.value.class_code || null,
      weekdays: [newClass.value.weekday],
      start_time: newClass.value.start_time,
      end_time: newClass.value.end_time,
      capacity: newClass.value.capacity,
      business_mode: venue?.business_mode ?? 'self_operated',
      full_term_price: newClass.value.full_term_price,
      single_session_enabled: newClass.value.single_session_enabled,
      single_session_prepay: newClass.value.single_session_enabled && newClass.value.single_session_prepay,
      single_session_opening_mode: newClass.value.single_session_enabled ? newClass.value.single_session_opening_mode : 'standard',
      single_session_opens_at: newClass.value.single_session_enabled && newClass.value.single_session_opening_mode === 'scheduled'
        ? new Date(`${newClass.value.single_session_opens_at}:00+08:00`).toISOString()
        : null,
      makeup_point_units: makeupUnits(newClass.value.makeup_points),
      single_session_price: Number.isFinite(newClass.value.single_session_price) ? newClass.value.single_session_price : null,
      full_term_registration_opens_at: newClass.value.full_term_registration_opens_at
        ? new Date(newClass.value.full_term_registration_opens_at + ':00+08:00').toISOString()
        : null,
      is_open_for_registration: newClass.value.is_open_for_registration,
      is_active: newClass.value.is_active,
    })

    classes.value.push(created)

    showCreateForm.value = false
  } catch (err) {
    saveErrorMessage.value =
      err instanceof Error ? err.message : '新增期課失敗'
  } finally {
    saving.value = false
  }
}
async function saveEditedClass() {
  saveErrorMessage.value = ''

  if (
    !editingClassId.value ||
    !editClass.value.venue_id ||
    !editClass.value.term_id ||
    !editClass.value.name.trim()
  ) {
    saveErrorMessage.value = '請填寫場地、期別與課程名稱'
    return
  }

  if (editClass.value.capacity <= 0) {
    saveErrorMessage.value = '名額必須大於 0'
    return
  }

  if (editClass.value.full_term_price < 0) {
    saveErrorMessage.value = '期課費用不可小於 0'
    return
  }
  if (editClass.value.single_session_enabled &&
      (editClass.value.single_session_price === null || !Number.isFinite(editClass.value.single_session_price) ||
        editClass.value.single_session_price < 0)) {
    saveErrorMessage.value = '請輸入有效的單堂價格'
    return
  }

  saving.value = true

  try {
    const venue = venueMap.value.get(editClass.value.venue_id)

    const updated = await updateAdminClass(editingClassId.value, {
      venue_id: editClass.value.venue_id,
      term_id: editClass.value.term_id,
      name: editClass.value.name,
      class_code: editClass.value.class_code || null,
      weekdays: [editClass.value.weekday],
      start_time: editClass.value.start_time,
      end_time: editClass.value.end_time,
      capacity: editClass.value.capacity,
      business_mode: venue?.business_mode ?? 'self_operated',
      full_term_price: editClass.value.full_term_price,
      single_session_enabled: editClass.value.single_session_enabled,
      single_session_prepay: editClass.value.single_session_enabled && editClass.value.single_session_prepay,
      single_session_opening_mode: editClass.value.single_session_enabled ? editClass.value.single_session_opening_mode : 'standard',
      single_session_opens_at: editClass.value.single_session_enabled && editClass.value.single_session_opening_mode === 'scheduled'
        ? new Date(`${editClass.value.single_session_opens_at}:00+08:00`).toISOString()
        : null,
      makeup_point_units: makeupUnits(editClass.value.makeup_points),
      single_session_price: Number.isFinite(editClass.value.single_session_price) ? editClass.value.single_session_price : null,
      full_term_registration_opens_at: editClass.value.full_term_registration_opens_at
        ? new Date(editClass.value.full_term_registration_opens_at + ':00+08:00').toISOString()
        : null,
      is_open_for_registration: editClass.value.is_open_for_registration,
      is_active: editClass.value.is_active,
    })

    const index = classes.value.findIndex((item) => item.id === updated.id)

    if (index !== -1) {
      classes.value[index] = updated
    }

    editingClassId.value = null
  } catch (err) {
    saveErrorMessage.value =
      err instanceof Error ? err.message : '更新期課失敗'
  } finally {
    saving.value = false
  }
}

async function removeEditedClass() {
  const course = classes.value.find((item) => item.id === editingClassId.value)
  if (!course || saving.value || deletingClass.value) return
  const label = [course.class_code, course.name].filter(Boolean).join('｜')
  if (!window.confirm('確定永久刪除「' + label + '」及其課表？此操作無法復原。')) return

  deletingClass.value = true
  saveErrorMessage.value = ''
  deletedClassMessage.value = ''
  try {
    await deleteUnregisteredClass(course.id)
    classes.value = classes.value.filter((item) => item.id !== course.id)
    if (managingSessionsClass.value?.id === course.id) closeSessionsPanel()
    if (editingClassId.value === course.id) closeEditForm()
    deletedClassMessage.value = '已刪除「' + label + '」。'
  } catch (error) {
    saveErrorMessage.value = error instanceof Error ? error.message : '無法刪除班級。'
  } finally {
    deletingClass.value = false
  }
}

async function saveDiscountSettings() {
  discountMessage.value = ''
  discountError.value = ''
  const thresholds = new Set(discountTiers.value.map((tier) => tier.minimum))
  if (thresholds.size !== discountTiers.value.length || discountTiers.value.some((tier) =>
    !Number.isInteger(tier.minimum) || tier.minimum < 2 || tier.minimum > 2147483647 ||
    !Number.isFinite(tier.percent) || tier.percent < 0.01 || tier.percent > 100 ||
    tier.percent !== Number(tier.percent.toFixed(2))
  )) {
    discountError.value = '堂數至少 2 堂且不可重複，折扣介於 0.01 至 100，最多兩位小數。'
    return
  }
  discountSaving.value = true
  try {
    const saved = await updateRegistrationSettings({
      enabled: discountEnabled.value,
      full_term_discount_tiers: [...discountTiers.value].sort((a, b) => a.minimum - b.minimum),
    })
    discountEnabled.value = saved.enabled
    discountTiers.value = saved.full_term_discount_tiers
    discountMessage.value = '多堂期課優惠設定已儲存。'
  } catch (err) {
    discountError.value = err instanceof Error ? err.message : '優惠設定儲存失敗'
  } finally {
    discountSaving.value = false
  }
}

onMounted(async () => {
  try {
    const [venueRows, termRows, classRows, discountSettings] = await Promise.all([
      fetchAdminVenues(),
      fetchAdminTerms(),
      fetchAdminClasses(),
      fetchRegistrationSettings(),
    ])

    venues.value = venueRows
    terms.value = termRows
    classes.value = classRows
    discountEnabled.value = discountSettings.enabled
    discountTiers.value = discountSettings.full_term_discount_tiers
  } catch (err) {
    errorMessage.value = err instanceof Error ? err.message : '期課資料載入失敗'
  } finally {
    loading.value = false
  }
})
</script>

<template>
  <section class="mx-auto max-w-5xl">
    <div class="flex flex-wrap items-start justify-between gap-4">
      <div>
        <h1 class="text-xl font-bold text-gray-900">期課管理</h1>
        <p class="mt-1 text-sm text-gray-500">
          管理場地、期別、課程費用、名額與報名開放狀態。
        </p>
      </div>

      <button
        type="button"
        class="rounded bg-gray-900 px-4 py-2 text-sm font-medium text-white"
        @click="openCreateForm"
      >
        ＋ 新增期課
      </button>
    </div>

    <div class="mt-6 rounded-lg border border-gray-200 bg-white p-5">
      <h2 class="font-bold text-gray-900">多堂期課優惠</h2>
      <p class="mt-1 text-sm text-gray-500">同一次報名，同一教室的開放期課可跨期合計，套用符合的最高堂數門檻。100 代表原價。</p>
      <label class="mt-4 flex items-center gap-2 text-sm">
        <input v-model="discountEnabled" type="checkbox" />
        啟用優惠
      </label>
      <div v-for="(tier, index) in discountTiers" :key="index" class="mt-3 flex flex-wrap items-end gap-3">
        <label class="text-sm">
          <span class="mb-1 block">最低期課堂數</span>
          <input v-model.number="tier.minimum" type="number" min="2" step="1" class="w-28 rounded border border-gray-300 px-3 py-2" />
        </label>
        <label class="text-sm">
          <span class="mb-1 block">折扣（98 = 98 折）</span>
          <input v-model.number="tier.percent" type="number" min="0.01" max="100" step="0.01" class="w-28 rounded border border-gray-300 px-3 py-2" />
        </label>
        <button type="button" :disabled="discountSaving" class="rounded border px-3 py-2 text-sm" @click="discountTiers.splice(index, 1)">移除</button>
      </div>
      <button type="button" :disabled="discountSaving" class="mt-3 block rounded border px-3 py-2 text-sm" @click="discountTiers.push({ minimum: 2, percent: 100 })">新增優惠級距</button>
      <p v-if="discountMessage" class="mt-3 text-sm text-green-700">{{ discountMessage }}</p>
      <p v-if="discountError" class="mt-3 text-sm text-red-600">{{ discountError }}</p>
      <button type="button" :disabled="discountSaving" class="mt-4 rounded bg-gray-900 px-4 py-2 text-sm font-medium text-white disabled:opacity-50" @click="saveDiscountSettings">
        {{ discountSaving ? '儲存中...' : '儲存優惠設定' }}
      </button>
    </div>

    <div
      v-if="showCreateForm"
      class="mt-6 rounded-lg border border-gray-200 bg-white p-5"
    >
      <div class="flex items-center justify-between gap-4">
        <h2 class="font-bold text-gray-900">新增期課</h2>

        <button
          type="button"
          class="text-sm text-gray-500"
          @click="closeCreateForm"
        >
          關閉
        </button>
      </div>

      <div class="mt-4 grid gap-4 md:grid-cols-2">
        <label class="text-sm">
          <span class="mb-1 block text-gray-600">場地</span>
          <select
            v-model="newClass.venue_id"
            class="w-full rounded border border-gray-300 px-3 py-2"
          >
            <option value="">請選擇場地</option>
            <option
              v-for="venue in venues"
              :key="venue.id"
              :value="venue.id"
            >
              {{ venue.name }}
            </option>
          </select>
        </label>

        <label class="text-sm">
          <span class="mb-1 block text-gray-600">期別</span>
          <select
            v-model="newClass.term_id"
            class="w-full rounded border border-gray-300 px-3 py-2"
          >
            <option value="">請選擇期別</option>
            <option
              v-for="term in availableTerms"
              :key="term.id"
              :value="term.id"
            >
              {{ term.name }}
            </option>
          </select>
        </label>

        <label class="text-sm">
          <span class="mb-1 block text-gray-600">課程名稱</span>
          <input
            v-model="newClass.name"
            type="text"
            placeholder="例如：週一 Zumba®"
            class="w-full rounded border border-gray-300 px-3 py-2"
          />
        </label>

        <label class="text-sm">
          <span class="mb-1 block text-gray-600">課程代號</span>
          <input v-model="newClass.class_code" type="text" placeholder="例如：F120" class="w-full rounded border border-gray-300 px-3 py-2 uppercase" />
        </label>

        <label class="text-sm">
          <span class="mb-1 block text-gray-600">星期</span>
          <select
            v-model.number="newClass.weekday"
            class="w-full rounded border border-gray-300 px-3 py-2"
          >
            <option v-for="day in 7" :key="day - 1" :value="day - 1">
              週{{ WEEKDAY_TEXT[day - 1] }}
            </option>
          </select>
        </label>

        <label class="text-sm">
          <span class="mb-1 block text-gray-600">開始時間</span>
          <input
            v-model="newClass.start_time"
            type="time"
            class="w-full rounded border border-gray-300 px-3 py-2"
          />
        </label>

        <label class="text-sm">
          <span class="mb-1 block text-gray-600">結束時間</span>
          <input
            v-model="newClass.end_time"
            type="time"
            class="w-full rounded border border-gray-300 px-3 py-2"
          />
        </label>

        <label class="text-sm">
          <span class="mb-1 block text-gray-600">名額</span>
          <input
            v-model.number="newClass.capacity"
            type="number"
            min="0"
            class="w-full rounded border border-gray-300 px-3 py-2"
          />
        </label>

        <label class="text-sm">
          <span class="mb-1 block text-gray-600">期課費用</span>
          <input
            v-model.number="newClass.full_term_price"
            type="number"
            min="0"
            class="w-full rounded border border-gray-300 px-3 py-2"
          />
        </label>
      </div>

      <div class="mt-4 flex flex-wrap gap-5 text-sm">
        <label class="flex items-center gap-2">
          <input
            v-model="newClass.is_open_for_registration"
            type="checkbox"
          />
          開放期課報名
        </label>
        <label class="flex flex-wrap items-center gap-2">
          期課開放時間（台北時間，留空即時開放）
          <input v-model="newClass.full_term_registration_opens_at" type="datetime-local" step="60" class="rounded border border-gray-300 px-2 py-1" />
        </label>
        <label class="flex items-center gap-2">
          <input v-model="newClass.single_session_enabled" type="checkbox" />
          允許單堂報名
        </label>
        <label v-if="newClass.single_session_enabled" class="flex items-center gap-2">
          <input v-model="newClass.single_session_prepay" type="checkbox" />
          單堂須課前付款
        </label>
        <label v-if="newClass.single_session_enabled" class="flex flex-wrap items-center gap-2">
          單堂開放時間
          <select v-model="newClass.single_session_opening_mode" class="rounded border border-gray-300 px-2 py-1">
            <option value="standard">課前 36 小時</option>
            <option value="immediate">儲存後立即開放</option>
            <option value="scheduled">指定開放時間</option>
          </select>
        </label>
        <label v-if="newClass.single_session_enabled && newClass.single_session_opening_mode === 'scheduled'" class="flex flex-wrap items-center gap-2">
          開放時間（台北）
          <input v-model="newClass.single_session_opens_at" type="datetime-local" required class="rounded border border-gray-300 px-2 py-1" />
        </label>
        <label class="flex items-center gap-2">
          單堂價格
          <input v-model.number="newClass.single_session_price" type="number"
            min="0" step="0.01" :required="newClass.single_session_enabled"
            class="w-28 rounded border border-gray-300 px-2 py-1" />
        </label>
        <label class="flex items-center gap-2">
          每堂補課點數
          <input v-model.number="newClass.makeup_points" type="number" min="0.5" step="0.5"
            placeholder="依堂次時長" class="w-28 rounded border border-gray-300 px-2 py-1" />
        </label>

        <label class="flex items-center gap-2">
          <input
            v-model="newClass.is_active"
            type="checkbox"
          />
          啟用課程
        </label>
      </div>


      <div class="mt-5 flex justify-end">
        <button
          type="button"
          :disabled="saving"
          class="rounded bg-gray-900 px-5 py-2 text-sm font-medium text-white disabled:cursor-not-allowed disabled:opacity-50"
          @click="saveNewClass"
        >
          {{ saving ? '儲存中...' : '儲存期課' }}
        </button>
      </div>
    </div>

    <div
      v-if="editingClassId"
      class="mt-6 rounded-lg border border-gray-200 bg-white p-5"
    >
      <div class="flex items-center justify-between gap-4">
        <h2 class="font-bold text-gray-900">編輯期課</h2>

        <button
          type="button"
          class="text-sm text-gray-500"
          @click="closeEditForm"
        >
          關閉
        </button>
      </div>

      <div class="mt-4 grid gap-4 md:grid-cols-2">
        <label class="text-sm">
          <span class="mb-1 block text-gray-600">場地</span>
          <select
            v-model="editClass.venue_id"
            class="w-full rounded border border-gray-300 px-3 py-2"
          >
            <option value="">請選擇場地</option>
            <option
              v-for="venue in venues"
              :key="venue.id"
              :value="venue.id"
            >
              {{ venue.name }}
            </option>
          </select>
        </label>

        <label class="text-sm">
          <span class="mb-1 block text-gray-600">期別</span>
          <select
            v-model="editClass.term_id"
            class="w-full rounded border border-gray-300 px-3 py-2"
          >
            <option value="">請選擇期別</option>
            <option
              v-for="term in editAvailableTerms"
              :key="term.id"
              :value="term.id"
            >
              {{ term.name }}
            </option>
          </select>
        </label>

        <label class="text-sm">
          <span class="mb-1 block text-gray-600">課程名稱</span>
          <input
            v-model="editClass.name"
            type="text"
            class="w-full rounded border border-gray-300 px-3 py-2"
          />
        </label>

        <label class="text-sm">
          <span class="mb-1 block text-gray-600">課程代號</span>
          <input v-model="editClass.class_code" type="text" placeholder="例如：F120" class="w-full rounded border border-gray-300 px-3 py-2 uppercase" />
        </label>

        <label class="text-sm">
          <span class="mb-1 block text-gray-600">星期</span>
          <select
            v-model.number="editClass.weekday"
            class="w-full rounded border border-gray-300 px-3 py-2"
          >
            <option v-for="day in 7" :key="day - 1" :value="day - 1">
              週{{ WEEKDAY_TEXT[day - 1] }}
            </option>
          </select>
        </label>

        <label class="text-sm">
          <span class="mb-1 block text-gray-600">開始時間</span>
          <input
            v-model="editClass.start_time"
            type="time"
            class="w-full rounded border border-gray-300 px-3 py-2"
          />
        </label>

        <label class="text-sm">
          <span class="mb-1 block text-gray-600">結束時間</span>
          <input
            v-model="editClass.end_time"
            type="time"
            class="w-full rounded border border-gray-300 px-3 py-2"
          />
        </label>

        <label class="text-sm">
          <span class="mb-1 block text-gray-600">名額</span>
          <input
            v-model.number="editClass.capacity"
            type="number"
            min="1"
            class="w-full rounded border border-gray-300 px-3 py-2"
          />
        </label>

        <label class="text-sm">
          <span class="mb-1 block text-gray-600">期課費用</span>
          <input
            v-model.number="editClass.full_term_price"
            type="number"
            min="0"
            class="w-full rounded border border-gray-300 px-3 py-2"
          />
        </label>
      </div>

      <div class="mt-4 flex flex-wrap gap-5 text-sm">
        <label class="flex items-center gap-2">
          <input
            v-model="editClass.is_open_for_registration"
            type="checkbox"
          />
          開放期課報名
        </label>
        <label class="flex flex-wrap items-center gap-2">
          期課開放時間（台北時間，留空即時開放）
          <input v-model="editClass.full_term_registration_opens_at" type="datetime-local" step="60" class="rounded border border-gray-300 px-2 py-1" />
        </label>
        <label class="flex items-center gap-2">
          <input v-model="editClass.single_session_enabled" type="checkbox" />
          允許單堂報名
        </label>
        <label v-if="editClass.single_session_enabled" class="flex items-center gap-2">
          <input v-model="editClass.single_session_prepay" type="checkbox" />
          單堂須課前付款
        </label>
        <label v-if="editClass.single_session_enabled" class="flex flex-wrap items-center gap-2">
          單堂開放時間
          <select v-model="editClass.single_session_opening_mode" class="rounded border border-gray-300 px-2 py-1">
            <option value="standard">課前 36 小時</option>
            <option value="immediate">儲存後立即開放</option>
            <option value="scheduled">指定開放時間</option>
          </select>
        </label>
        <label v-if="editClass.single_session_enabled && editClass.single_session_opening_mode === 'scheduled'" class="flex flex-wrap items-center gap-2">
          開放時間（台北）
          <input v-model="editClass.single_session_opens_at" type="datetime-local" required class="rounded border border-gray-300 px-2 py-1" />
        </label>
        <label class="flex items-center gap-2">
          單堂價格
          <input v-model.number="editClass.single_session_price" type="number"
            min="0" step="0.01" :required="editClass.single_session_enabled"
            class="w-28 rounded border border-gray-300 px-2 py-1" />
        </label>
        <label class="flex items-center gap-2">
          每堂補課點數
          <input v-model.number="editClass.makeup_points" type="number" min="0.5" step="0.5"
            placeholder="依堂次時長" class="w-28 rounded border border-gray-300 px-2 py-1" />
        </label>

        <label class="flex items-center gap-2">
          <input
            v-model="editClass.is_active"
            type="checkbox"
          />
          啟用課程
        </label>
      </div>

      <p v-if="saveErrorMessage" class="mt-4 text-sm text-red-600">
        {{ saveErrorMessage }}
      </p>

      <div class="mt-5 flex justify-between gap-3">
        <button
          type="button"
          :disabled="saving || deletingClass"
          class="rounded border border-red-300 px-4 py-2 text-sm font-medium text-red-700 disabled:opacity-50"
          @click="removeEditedClass"
        >
          {{ deletingClass ? '刪除中...' : '刪除未報名班級' }}
        </button>
        <button
          type="button"
          :disabled="saving || deletingClass"
          class="rounded bg-gray-900 px-5 py-2 text-sm font-medium text-white disabled:cursor-not-allowed disabled:opacity-50"
          @click="saveEditedClass"
        >
          {{ saving ? '儲存中...' : '儲存修改' }}
        </button>
      </div>
    </div>

    <p v-if="deletedClassMessage" role="status" class="mt-4 text-sm text-green-700">{{ deletedClassMessage }}</p>

    <AdminDailySessionAttendance />

    <AdminClassSessionsPanel
      v-if="managingSessionsClass"
      :class-id="managingSessionsClass.id"
      :class-name="managingSessionsClass.name"
      @close="closeSessionsPanel"
    />

    <p v-if="loading" class="mt-6 text-sm text-gray-500">載入中...</p>

    <p v-else-if="errorMessage" class="mt-6 text-sm text-red-600">
      {{ errorMessage }}
    </p>

    <div v-else class="mt-6 overflow-x-auto">
      <table class="min-w-full divide-y divide-gray-200 text-sm">
        <thead>
          <tr class="text-left text-gray-500">
            <th class="py-2 pr-4">課程</th>
            <th class="py-2 pr-4">場地</th>
            <th class="py-2 pr-4">期別</th>
            <th class="py-2 pr-4">上課時間</th>
            <th class="py-2 pr-4">期課費用</th>
            <th class="py-2 pr-4">名額</th>
            <th class="py-2 pr-4">報名狀態</th>
            <th class="py-2 pr-4">操作</th>
          </tr>
        </thead>

        <tbody class="divide-y divide-gray-100">
          <tr v-for="danceClass in sortedClasses" :key="danceClass.id">
            <td class="py-3 pr-4 font-medium text-gray-900">
              {{ danceClass.class_code ? `${danceClass.class_code}｜` : '' }}{{ danceClass.name }}
            </td>

            <td class="py-3 pr-4">
              {{ venueMap.get(danceClass.venue_id)?.name ?? '未知場地' }}
            </td>

            <td class="py-3 pr-4">
              {{ termMap.get(danceClass.term_id)?.name ?? '未知期別' }}
            </td>

            <td class="py-3 pr-4">
              {{ formatWeekdays(danceClass.weekdays) }}
              {{ formatTime(danceClass.start_time) }}–{{ formatTime(danceClass.end_time) }}
            </td>

            <td class="py-3 pr-4">
              {{ formatPrice(danceClass.full_term_price) }}
            </td>

            <td class="py-3 pr-4">
              {{ danceClass.capacity }} 人
            </td>

            <td class="py-3 pr-4">
              <span
                :class="
                  danceClass.is_open_for_registration
                    ? 'text-green-700'
                    : 'text-gray-500'
                "
              >
                {{ !danceClass.is_open_for_registration ? '未開放' : danceClass.full_term_registration_opens_at && Date.parse(danceClass.full_term_registration_opens_at) > Date.now() ? '預約開放' : '開放報名' }}
              </span>
              <p class="mt-1 text-xs text-gray-600">
                {{ danceClass.single_session_enabled ? `單堂 ${formatPrice(danceClass.single_session_price ?? 0)}` : '單堂未開放' }}
              </p>
            </td>

            <td class="py-3 pr-4">
              <button
                type="button"
                class="rounded border border-gray-300 px-3 py-1 text-xs font-medium text-gray-700 hover:bg-gray-50"
                @click="openEditForm(danceClass)"
              >
                編輯
              </button>
                <button
                  type="button"
                  class="ml-2 rounded border border-gray-300 px-3 py-1 text-xs font-medium text-gray-700 hover:bg-gray-50"
                  @click="openSessionsPanel(danceClass)"
                >
                  上課日期
                </button>
            </td>
          </tr>
        </tbody>
      </table>

      <p v-if="classes.length === 0" class="mt-4 text-sm text-gray-500">
        目前沒有期課資料。
      </p>
    </div>
  </section>
</template>












