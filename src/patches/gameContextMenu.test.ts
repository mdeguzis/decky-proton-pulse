import { beforeEach, describe, expect, it, vi } from 'vitest';

const { findModuleByExport, afterPatch, logMock } = vi.hoisted(() => ({
  findModuleByExport: vi.fn(),
  afterPatch: vi.fn(() => ({ unpatch: vi.fn() })),
  logMock: vi.fn(),
}));

vi.mock('react/jsx-dev-runtime', () => ({ jsxDEV: vi.fn(), Fragment: 'Fragment' }));
vi.mock('@decky/ui', () => ({
  afterPatch,
  fakeRenderComponent: (fn: any) => ({ type: fn.marker }),
  findInReactTree: vi.fn(),
  findInTree: vi.fn(),
  findModuleByExport,
  MenuItem: 'MenuItem',
  Navigation: {},
  showModal: vi.fn(),
}));
vi.mock('../components/ReportDetailModal', () => ({ SystemRequirementsCompareModal: 'X' }));
vi.mock('../lib/pageState', () => ({ pageState: {}, dispatchNavigate: vi.fn(), rememberReturnPath: vi.fn() }));
vi.mock('../lib/logger', () => ({ logFrontendEvent: logMock }));
vi.mock('../lib/i18n', () => ({ t: () => ({}) }));
vi.mock('../lib/gameContext', () => ({ selectMenuAppContext: vi.fn() }));

import { findLibraryContextMenu, patchGameContextMenu } from './gameContextMenu';

describe('findLibraryContextMenu', () => {
  beforeEach(() => {
    findModuleByExport.mockReset();
    logMock.mockReset();
  });

  it('returns the render component when Steam exposes it', () => {
    class Menu {}
    const sibling = Object.assign(() => 'navigator:', { marker: Menu, toString: () => 'navigator:' });
    findModuleByExport.mockReturnValue({ a: () => 'other', b: sibling });
    expect(findLibraryContextMenu()).toBe(Menu);
    expect(logMock).not.toHaveBeenCalled();
  });

  it('returns null and warns when the module is missing (Vite-based Steam)', () => {
    findModuleByExport.mockReturnValue(undefined);
    expect(findLibraryContextMenu()).toBeNull();
    expect(logMock).toHaveBeenCalledWith('WARNING', expect.stringContaining('module not found'), expect.any(Object));
  });

  it('returns null and warns when no export renders the menu', () => {
    findModuleByExport.mockReturnValue({ a: () => 'other' });
    expect(findLibraryContextMenu()).toBeNull();
    expect(logMock).toHaveBeenCalledWith('WARNING', expect.stringContaining('sibling not found'), expect.any(Object));
  });

  it('returns null instead of throwing when the lookup throws', () => {
    findModuleByExport.mockImplementation(() => { throw new Error('no webpack'); });
    expect(findLibraryContextMenu()).toBeNull();
    expect(logMock).toHaveBeenCalledWith('WARNING', expect.stringContaining('threw'), { reason: 'Error: no webpack' });
  });
});

describe('patchGameContextMenu', () => {
  it('skips patching when the menu component was not found', () => {
    afterPatch.mockClear();
    const p = patchGameContextMenu(null);
    expect(afterPatch).not.toHaveBeenCalled();
    expect(() => p.unpatch()).not.toThrow();
  });

  it('patches render when the component exists', () => {
    afterPatch.mockClear();
    class Menu { render() { return null; } }
    patchGameContextMenu(Menu);
    expect(afterPatch).toHaveBeenCalledWith(Menu.prototype, 'render', expect.any(Function));
  });
});
