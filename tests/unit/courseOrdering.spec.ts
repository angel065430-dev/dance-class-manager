import { afterEach, describe, expect, it, vi } from 'vitest'
import { flushPromises, mount } from '@vue/test-utils'
import type { ClassWithAvailability } from '@/types/database'
import CoursesView from '@/pages/student/CoursesView.vue'

const mocks = vi.hoisted(() => ({
  loggedIn: false,
  classes: vi.fn(),
  sessions: vi.fn(),
  singles: vi.fn(),
  submit: vi.fn(),
}))

vi.mock('@/composables/useAuth', async () => {
  const { ref } = await import('vue')
  return { useAuth: () => ({ isLoggedIn: ref(mocks.loggedIn), isAdmin: ref(false) }) }
})
vi.mock('vue-router', () => ({ useRouter: () => ({ push: vi.fn() }) }))
vi.mock('@/services/classes', () => ({ fetchOpenClasses: mocks.classes }))
vi.mock('@/services/classSessions', () => ({ fetchPublicClassSessions: mocks.sessions }))
vi.mock('@/services/registrations', () => ({
  fetchOpenSingleSessionOptions: mocks.singles,
  submitFullTermRegistrations: mocks.submit,
  previewFullTermPrice: vi.fn(),
  generateIdempotencyKey: vi.fn(),
  submitSingleSessionRegistration: vi.fn(),
}))

function course(code: string, weekdays: number[], time: string, overrides: Partial<ClassWithAvailability> = {}): ClassWithAvailability {
  return {
    id: code, class_code: code, name: code, weekdays, start_time: time, end_time: '22:00:00',
    venue_id: 'venue', term_id: 'term', capacity: 17, business_mode: 'self_operated',
    full_term_price: 2550, single_session_price: 300, default_base_makeup_capacity: 0,
    is_open_for_registration: true, is_active: true, venue_name: '福和', venue_address: null,
    term_name: '2027', remaining_seats: 17, ...overrides,
  }
}

describe('course list weekday ordering', () => {
  afterEach(() => vi.clearAllMocks())

  it.each([false, true])('orders weekly terms for loggedIn=%s and preserves availability and single-session order', async (loggedIn) => {
    mocks.loggedIn = loggedIn
    mocks.classes.mockResolvedValue([
      course('F6133', [6], '13:30:00'),
      course('F121', [1], '21:10:00'),
      course('SUN', [0], '09:00:00'),
      course('F320', [3], '20:30:00'),
      course('CLOSED_SAT', [6], '10:00:00', { is_open_for_registration: false }),
      course('F120', [1], '20:10:00', { full_term_registration_opens_at: '2099-12-31T04:00:00Z' }),
      course('F5203', [5], '20:30:00', { remaining_seats: 0 }),
      course('MULTI', [0, 2], '10:00:00'),
      course('CLOSED_MON', [1], '09:00:00', { is_open_for_registration: false }),
      course('NO_DAY', [], '09:00:00'),
    ])
    mocks.sessions.mockResolvedValue([])
    mocks.singles.mockResolvedValue([
      { session_id: '1', class_code: 'SINGLE-SAT', start_at: '2027-02-20T05:30:00Z', remaining_seats: 1, price: 500, no_show_count: 0 },
      { session_id: '2', class_code: 'SINGLE-MON', start_at: '2027-02-22T12:10:00Z', remaining_seats: 1, price: 300, no_show_count: 0 },
    ])
    const wrapper = mount(CoursesView, { global: { stubs: ['RouterLink'] } })
    try {
      await flushPromises()
      const rows = wrapper.findAll('li > details')
      expect(rows.map((row) => row.get('summary').text().split('｜')[0])).toEqual([
        'F120', 'F121', 'MULTI', 'F320', 'F5203', 'F6133', 'SUN', 'NO_DAY', 'CLOSED_MON', 'CLOSED_SAT',
      ])
      const closed = wrapper.findAll('details').find((el) => el.get('summary').text() === '已截止期課')
      expect(closed?.findAll('li').length).toBe(2)
      expect(wrapper.text().indexOf('SINGLE-SAT')).toBeLessThan(wrapper.text().indexOf('SINGLE-MON'))
      if (loggedIn) {
        expect(rows[0]!.get('input').attributes('disabled')).toBeDefined()
        expect(rows[1]!.get('input').attributes('disabled')).toBeUndefined()
        expect(rows[4]!.get('input').attributes('disabled')).toBeDefined()
        expect(rows[8]!.get('input').attributes('disabled')).toBeDefined()
      } else {
        expect(wrapper.findAll('input[type="checkbox"]')).toHaveLength(0)
      }
      expect(mocks.submit).not.toHaveBeenCalled()
    } finally {
      wrapper.unmount()
    }
  })
})
