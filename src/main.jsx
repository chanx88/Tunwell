import React from 'react';
import { createRoot } from 'react-dom/client';
import App from './App.jsx';
import './index.css';

// 提前标记平台，CSS 据此调整标题栏布局（macOS 沉浸式标题栏 vs Windows/Linux 原生标题栏）
document.documentElement.dataset.platform = window.api?.platform || 'darwin';

createRoot(document.getElementById('root')).render(
  <React.StrictMode>
    <App />
  </React.StrictMode>
);
