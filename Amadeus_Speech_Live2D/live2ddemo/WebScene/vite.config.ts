import { defineConfig } from 'vite';

// base 使用相对路径：生产构建会由 App 本地加载，不能依赖开发服务器根路径 "/"。
export default defineConfig({
  base: './',
  build: { outDir: 'dist', target: 'es2020' },
});
