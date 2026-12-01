import { beforeEach, describe, expect, it, vi } from 'vitest';

const { findModuleByExport, findVar, afterPatch, logMock } = vi.hoisted(() => ({
  findModuleByExport: vi.fn(),
  findVar: vi.fn(),
  afterPatch: vi.fn(() => ({ unpatch: vi.fn() })),
  logMock: vi.fn(),
}));

vi.mock('react/jsx-dev-runtime', () => ({ jsxDEV: (type: any, props: any, key: any) => ({ type, props, key }), Fragment: 'Fragment' }));
vi.mock('@decky/ui', () => ({
  afterPatch,
  fakeRenderComponent: (fn: any) => ({ type: fn.marker }),
  findInReactTree: vi.fn(),
  findInTree: vi.fn(),
  findModuleByExport,
  findVar,
  MenuItem: 'MenuItem',
  Navigation: {},
  showModal: vi.fn(),
}));
vi.mock('../components/ReportDetailModal', () => ({ SystemRequirementsCompareModal: 'X' }));
vi.mock('../lib/pageState', () => ({ pageState: {}, dispatchNavigate: vi.fn(), rememberReturnPath: vi.fn() }));
vi.mock('../lib/logger', () => ({ logFrontendEvent: logMock }));
vi.mock('../lib/i18n', () => ({ t: () => ({}) }));
vi.mock('../lib/gameContext', () => ({ selectMenuAppContext: vi.fn() }));

import {
  findLibraryContextMenu,
  findViteGameContextMenu,
  patchAnyGameContextMenu,
  patchGameContextMenu,
  patchViteGameContextMenu,
} from './gameContextMenu';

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

  it('returns null and logs at DEBUG when the module is missing (Vite-based Steam)', () => {
    findModuleByExport.mockReturnValue(undefined);
    expect(findLibraryContextMenu()).toBeNull();
    expect(logMock).toHaveBeenCalledWith('DEBUG', expect.stringContaining('module not found'), expect.any(Object));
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

// Shape of the Vite client's game menu class (Steam beta, 2026-12-01).
class ViteMenu {
  props: any;
  constructor(props: any) { this.props = props; }
  GetTargetApps() { return this.props.targets ?? [this.props.overview]; }
  GetPrimaryActionMenuItem() { return 'play'; }
  BuildManageSubmenu() { return 'manage'; }
}

describe('findViteGameContextMenu', () => {
  beforeEach(() => { findVar.mockReset(); logMock.mockReset(); });

  it('finds the class by its method names', () => {
    findVar.mockImplementation((filter: (v: any) => boolean) => [() => 0, ViteMenu].find(filter));
    expect(findViteGameContextMenu()).toBe(ViteMenu);
  });

  it('returns null and warns when no class matches', () => {
    findVar.mockReturnValue(undefined);
    expect(findViteGameContextMenu()).toBeNull();
    expect(logMock).toHaveBeenCalledWith('WARNING', expect.stringContaining('not found'), expect.any(Object));
  });

  it('returns null instead of throwing when findVar throws', () => {
    findVar.mockImplementation(() => { throw new Error('boom'); });
    expect(findViteGameContextMenu()).toBeNull();
  });
});

describe('patchViteGameContextMenu', () => {
  // Real after-patch semantics: call the original with `this`, then the handler.
  const realAfterPatch = (obj: any, prop: string, handler: any) => {
    const original = obj[prop];
    obj[prop] = function (this: any, ...args: any[]) { return handler.call(this, args, original.apply(this, args)); };
    return { unpatch: () => { obj[prop] = original; } };
  };

  beforeEach(() => { afterPatch.mockReset(); afterPatch.mockImplementation(realAfterPatch as any); });

  it('adds Proton Pulse right after the Manage submenu for a single game', () => {
    const p = patchViteGameContextMenu(ViteMenu);
    const out: any = new ViteMenu({ overview: { appid: 1091500 } }).BuildManageSubmenu();
    expect(Array.isArray(out)).toBe(true);
    expect(out[0]).toBe('manage');
    expect(out[1].key).toBe('proton-pulse-configure');
    p.unpatch();
    expect(new ViteMenu({ overview: { appid: 1 } }).BuildManageSubmenu()).toBe('manage');
  });

  it('leaves multi-select menus alone', () => {
    const p = patchViteGameContextMenu(ViteMenu);
    const out = new ViteMenu({ overview: { appid: 1 }, targets: [{ appid: 1 }, { appid: 2 }] }).BuildManageSubmenu();
    expect(out).toBe('manage');
    p.unpatch();
  });

  it('skips patching when the class was not found', () => {
    expect(() => patchViteGameContextMenu(null).unpatch()).not.toThrow();
    expect(afterPatch).not.toHaveBeenCalled();
  });
});

describe('patchAnyGameContextMenu', () => {
  it('falls back to the Vite menu when the legacy module is missing', () => {
    findModuleByExport.mockReturnValue(undefined);
    findVar.mockImplementation((filter: (v: any) => boolean) => [ViteMenu].find(filter));
    afterPatch.mockReset();
    afterPatch.mockReturnValue({ unpatch: vi.fn() });
    patchAnyGameContextMenu();
    expect(afterPatch).toHaveBeenCalledWith(ViteMenu.prototype, 'BuildManageSubmenu', expect.any(Function));
  });
});
